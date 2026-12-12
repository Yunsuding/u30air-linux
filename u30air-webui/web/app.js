let isAuthed = false;
let pollTimer = null;
let netTimer = null;
let currentActiveTab = 'overview';
let _overviewInFlight = false;
let _netInFlight = false;
let _toastTimer = null;
let _authPromptActive = false;
let _lastAuthPromptAt = 0;

function escapeHtml(str) {
  return String(str ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

function escapeJs(str) {
  return String(str ?? '')
    .replace(/\\/g, '\\\\')
    .replace(/'/g, "\\'")
    .replace(/\r/g, '')
    .replace(/\n/g, '\\n')
    .replace(/&/g, '&amp;')
    .replace(/"/g, '&quot;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;');
}

function escapeAttr(str) {
  return escapeJs(str);
}

const LONG_API_TIMEOUTS = {
  'sim.switch': 120000,
  'sim.flash_switch': 120000,
  'euicc.download': 130000,
  'euicc.enable': 90000,
  'euicc.disable': 90000,
  'euicc.delete': 90000,
  'euicc.notif_process': 90000,
  'vpn.mihomo_update': 120000,
  'vpn.sub_refresh': 120000,
  'vpn.refresh_sub': 120000,
  'vpn.sub_add': 120000,
  'vpn.engine_install': 120000,
  'vowifi.probe': 115000,
  'ussd.send': 65000,
  'cellular.redial': 65000,
  'sim.probe_slot': 60000
};

// 安全 HTTP JSON 请求封装 (带 AbortController 超时、非 JSON 容错与 401 防抖鉴权)
async function fetchJson(url, fetchOpts = {}, opts = {}) {
  const timeoutMs = Number(opts.timeout || opts.timeoutMs || 25000);
  const ctrl = typeof AbortController !== 'undefined' ? new AbortController() : null;
  const timer = (ctrl && timeoutMs > 0) ? setTimeout(() => ctrl.abort(), timeoutMs) : null;
  try {
    const reqInit = { ...fetchOpts };
    if (ctrl && !reqInit.signal) reqInit.signal = ctrl.signal;
    const resp = await fetch(url, reqInit);
    if (resp.status === 401 && !opts.skipAuthHandling) {
      handleAuthRequired(true);
      return { ok: 0, status: 401, error: 'unauthorized' };
    }
    const rawText = await resp.text();
    let parsed = null;
    if (rawText) {
      try {
        parsed = JSON.parse(rawText);
      } catch (_e) {
        parsed = null;
      }
    }
    if (!resp.ok) {
      if (parsed && typeof parsed === 'object') {
        if (parsed.ok === undefined) parsed.ok = 0;
        if (!parsed.error) parsed.error = 'HTTP ' + resp.status;
        if (parsed.status === undefined) parsed.status = resp.status;
        return parsed;
      }
      const detail = String(rawText || '').replace(/<[^>]*>/g, ' ').replace(/\s+/g, ' ').trim().slice(0, 180);
      return {
        ok: 0,
        status: resp.status,
        error: 'HTTP ' + resp.status,
        detail: detail || resp.statusText || ''
      };
    }
    if (parsed && typeof parsed === 'object') {
      return parsed;
    }
    return {
      ok: 0,
      status: resp.status,
      error: 'HTTP ' + resp.status,
      detail: String(rawText || '').slice(0, 180) || 'Invalid JSON response'
    };
  } catch (err) {
    if (err && err.name === 'AbortError') {
      return { ok: 0, error: `请求超时 (${Math.max(1, Math.round(timeoutMs / 1000))}s)` };
    }
    return { ok: 0, error: String((err && err.message) || err) };
  } finally {
    if (timer) clearTimeout(timer);
  }
}

// 通用 API 调用桥接 (自动处理超时、非 JSON 响应与 401 鉴权)
async function apiCall(method, req = {}, opts = {}) {
  const timeoutMs = Number((opts && (opts.timeout || opts.timeoutMs)) || LONG_API_TIMEOUTS[method] || 25000);
  const res = await fetchJson('/api/call', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ method, req })
  }, { ...opts, timeout: timeoutMs });
  if (!res || (!res.ok && res.status !== 401 && res.error && res.error.startsWith('HTTP '))) {
    console.warn('API HTTP Error:', method, res);
  }
  return res;
}

// 防双击 / 防重入按钮锁封装
const _busyLocks = new Set();
const _busyButtons = new WeakSet();

async function withBusy(btnOrId, asyncFn, busyLabel = '', lockKey = '') {
  let btn = null;
  if (typeof btnOrId === 'string' && btnOrId) {
    btn = document.getElementById(btnOrId);
  } else if (btnOrId && btnOrId.nodeType === 1) {
    btn = btnOrId;
  }
  if (!btn && document.activeElement && document.activeElement.tagName === 'BUTTON') {
    btn = document.activeElement;
  }
  const resolvedKey = lockKey || (typeof btnOrId === 'string' && btnOrId ? `id:${btnOrId}` : (btn && btn.id ? `id:${btn.id}` : ''));
  if (resolvedKey && _busyLocks.has(resolvedKey)) return;
  if (btn && _busyButtons.has(btn)) return;

  if (resolvedKey) _busyLocks.add(resolvedKey);
  if (btn) _busyButtons.add(btn);

  const prevDisabled = btn ? btn.disabled : false;
  const prevHtml = (btn && busyLabel) ? btn.innerHTML : null;
  if (btn) {
    btn.disabled = true;
    btn.classList.add('opacity-60', 'cursor-not-allowed');
    if (busyLabel) btn.innerText = busyLabel;
  }
  try {
    return await asyncFn();
  } finally {
    if (resolvedKey) _busyLocks.delete(resolvedKey);
    if (btn) {
      _busyButtons.delete(btn);
      if (btn.dataset.keepBusy !== '1') {
        btn.disabled = prevDisabled;
        btn.classList.remove('opacity-60', 'cursor-not-allowed');
        if (prevHtml !== null) btn.innerHTML = prevHtml;
      }
    }
  }
}

// 通用受控轮询器 (setTimeout 串行链防并发堆积 + 连续报错指数退避 + maxErrors 自动熔断 + 页面隐藏自动暂停/唤醒)
const _managedPolls = new Map();

function stopManagedPoll(key) {
  const entry = _managedPolls.get(key);
  if (!entry) return;
  entry.stopped = true;
  if (entry.timer) {
    clearTimeout(entry.timer);
    entry.timer = null;
  }
  _managedPolls.delete(key);
}

function stopAllManagedPolls() {
  Array.from(_managedPolls.keys()).forEach(stopManagedPoll);
}

function isManagedPollActive(key) {
  return _managedPolls.has(key);
}

function startManagedPoll(key, asyncFn, intervalMs = 1500, opts = {}) {
  if (_managedPolls.has(key)) return;
  const maxErrors = opts.maxErrors ?? 12;
  const maxBackoffMs = opts.maxBackoffMs ?? 30000;
  const pauseWhenHidden = opts.pauseWhenHidden !== false;
  const hiddenIntervalMs = opts.hiddenIntervalMs || Math.max(intervalMs * 4, 10000);

  const entry = {
    key,
    timer: null,
    inFlight: false,
    stopped: false,
    errorCount: 0,
    pausedByHidden: false,
    wake: null
  };
  _managedPolls.set(key, entry);

  const scheduleNext = (delayMs) => {
    if (entry.stopped || !_managedPolls.has(key)) return;
    if (entry.timer) {
      clearTimeout(entry.timer);
      entry.timer = null;
    }
    if (document.hidden && pauseWhenHidden) {
      entry.pausedByHidden = true;
      return;
    }
    entry.pausedByHidden = false;
    const wait = (document.hidden && !pauseWhenHidden) ? Math.max(delayMs, hiddenIntervalMs) : delayMs;
    entry.timer = setTimeout(tick, Math.max(0, wait));
  };

  const tick = async () => {
    entry.timer = null;
    if (entry.stopped || !_managedPolls.has(key)) return;
    if (!isAuthed) {
      stopManagedPoll(key);
      return;
    }
    if (document.hidden && pauseWhenHidden) {
      entry.pausedByHidden = true;
      return;
    }
    if (entry.inFlight) return;
    entry.inFlight = true;
    try {
      const outcome = await asyncFn();
      if (entry.stopped || !_managedPolls.has(key)) return;
      if (outcome && outcome.stop) {
        stopManagedPoll(key);
        return;
      }
      if (outcome && outcome.error) {
        entry.errorCount += 1;
      } else {
        entry.errorCount = 0;
      }
    } catch (err) {
      console.warn(`ManagedPoll [${key}] error:`, err);
      entry.errorCount += 1;
    } finally {
      entry.inFlight = false;
    }
    if (entry.stopped || !_managedPolls.has(key)) return;
    if (entry.errorCount >= maxErrors) {
      stopManagedPoll(key);
      if (typeof opts.onMaxErrors === 'function') {
        try { opts.onMaxErrors(entry.errorCount); } catch (_e) {}
      }
      showToast(opts.errorToast || '状态轮询连续失败次数过多，已暂停自动刷新，请稍后手动刷新', false);
      return;
    }
    const nextDelay = entry.errorCount > 0
      ? Math.min(maxBackoffMs, Math.round(intervalMs * Math.pow(1.6, entry.errorCount)))
      : intervalMs;
    scheduleNext(nextDelay);
  };

  entry.wake = () => {
    if (entry.stopped || !_managedPolls.has(key) || document.hidden) return;
    if (!entry.inFlight) {
      scheduleNext(0);
    }
  };

  scheduleNext(opts.immediate ? 0 : intervalMs);
}

function showToast(msg, isSuccess = true) {
  const toast = document.getElementById('toast');
  const txtEl = document.getElementById('toast-text');
  const iconEl = document.getElementById('toast-icon');
  if (txtEl) txtEl.innerText = msg;
  if (iconEl) iconEl.innerText = isSuccess ? '✅' : '⚠️';
  if (!toast) return;
  if (_toastTimer) {
    clearTimeout(_toastTimer);
    _toastTimer = null;
  }
  toast.classList.remove('translate-y-24', 'opacity-0');
  _toastTimer = setTimeout(() => {
    toast.classList.add('translate-y-24', 'opacity-0');
    _toastTimer = null;
  }, 2800);
}

function _legacyExecCopy(str) {
  try {
    const ta = document.createElement('textarea');
    ta.value = String(str);
    ta.setAttribute('readonly', '');
    ta.style.position = 'fixed';
    ta.style.top = '-9999px';
    ta.style.left = '-9999px';
    ta.style.opacity = '0';
    document.body.appendChild(ta);
    ta.focus();
    ta.select();
    ta.setSelectionRange(0, ta.value.length);
    const ok = document.execCommand('copy');
    document.body.removeChild(ta);
    return !!ok;
  } catch (e) {
    return false;
  }
}

function copyToClipboard(text, label = 'IP 地址') {
  if (!text || text === '--' || text.includes('读取中')) return;
  const done = () => showToast(`已复制 ${label}: ${text}`);
  if (navigator.clipboard && window.isSecureContext && navigator.clipboard.writeText) {
    navigator.clipboard.writeText(text).then(done).catch(() => {
      if (_legacyExecCopy(text)) done();
      else showToast('复制失败，请手动选中复制', false);
    });
  } else if (_legacyExecCopy(text)) {
    done();
  } else {
    window.prompt(`请复制 ${label}:`, text);
  }
}

// 鉴权系统
async function checkAuthStatus() {
  const data = await fetchJson('/api/auth/status', {}, { skipAuthHandling: true, timeout: 15000 });
  if (data && data.authenticated) {
    isAuthed = true;
    _authPromptActive = false;
    document.getElementById('login-modal').classList.add('hidden');
    document.getElementById('top-user-name').innerText = data.username || 'ubuntu';
    fetchOverview();
    fetchRealtimeNet();
    startPolling();
    requestAnimationFrame(renderTrafficChart);
  } else {
    handleAuthRequired(false);
  }
}

function handleAuthRequired(showNotice = false) {
  const now = Date.now();
  const wasAuthed = isAuthed;
  isAuthed = false;
  stopPolling();
  stopAllManagedPolls();
  const modal = document.getElementById('login-modal');
  if (_authPromptActive && modal && !modal.classList.contains('hidden') && (now - _lastAuthPromptAt < 3000 || !wasAuthed)) {
    return;
  }
  _authPromptActive = true;
  _lastAuthPromptAt = now;
  if (modal) modal.classList.remove('hidden');
  if (wasAuthed && showNotice) {
    showToast('登录会话已失效，请重新登录', false);
  }
  const passEl = document.getElementById('login-pass');
  if (passEl && document.activeElement !== passEl) passEl.focus();
}

async function doLogin() {
  const u = document.getElementById('login-user').value.trim();
  const p = document.getElementById('login-pass').value;
  const rem = document.getElementById('login-remember').checked;
  const errEl = document.getElementById('login-error-msg');

  errEl.classList.add('hidden');
  if (!u || !p) {
    errEl.innerText = '请输入账号和密码';
    errEl.classList.remove('hidden');
    return;
  }

  return withBusy('btn-login', async () => {
    const res = await fetchJson('/api/login', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ username: u, password: p, remember: rem })
    }, { skipAuthHandling: true, timeout: 20000 });
    if (res && res.ok) {
      isAuthed = true;
      _authPromptActive = false;
      document.getElementById('login-modal').classList.add('hidden');
      document.getElementById('top-user-name').innerText = res.username || u;
      showToast('登录成功，欢迎回来');
      fetchOverview();
      fetchRealtimeNet();
      startPolling();
      requestAnimationFrame(renderTrafficChart);
    } else {
      errEl.innerText = (res && (res.error || res.detail)) || '用户名或密码不正确';
      errEl.classList.remove('hidden');
    }
  }, '正在验证凭证...', 'auth.login');
}

async function doLogout() {
  if (!confirm('确定退出当前登录状态？')) return;
  return withBusy(null, async () => {
    await fetchJson('/api/logout', { method: 'POST' }, { skipAuthHandling: true, timeout: 10000 });
    showToast('已安全退出登录');
    handleAuthRequired(false);
  }, '', 'auth.logout');
}

function togglePwdModalVisibility(show) {
  const t = show ? 'text' : 'password';
  ['pwd-old', 'pwd-new', 'pwd-confirm'].forEach(id => {
    const el = document.getElementById(id);
    if (el) el.type = t;
  });
}

function openPasswordModal() {
  const user = (document.getElementById('top-user-name')?.innerText || 'ubuntu').trim();
  const userEl = document.getElementById('pwd-modal-user');
  if (userEl) userEl.innerText = user;
  ['pwd-old', 'pwd-new', 'pwd-confirm'].forEach(id => {
    const el = document.getElementById(id);
    if (el) { el.value = ''; el.type = 'password'; }
  });
  const chk = document.getElementById('pwd-show-plain');
  if (chk) chk.checked = false;
  const errEl = document.getElementById('pwd-error-msg');
  if (errEl) { errEl.innerText = ''; errEl.classList.add('hidden'); }
  document.getElementById('password-modal').classList.remove('hidden');
  setTimeout(() => document.getElementById('pwd-old')?.focus(), 50);
}

function closePasswordModal() {
  ['pwd-old', 'pwd-new', 'pwd-confirm'].forEach(id => {
    const el = document.getElementById(id);
    if (el) { el.value = ''; el.type = 'password'; }
  });
  document.getElementById('password-modal').classList.add('hidden');
}

async function submitPasswordChange() {
  const oldPassword = document.getElementById('pwd-old').value;
  const newPassword = document.getElementById('pwd-new').value;
  const confirmPassword = document.getElementById('pwd-confirm').value;
  const errEl = document.getElementById('pwd-error-msg');
  const btn = document.getElementById('btn-pwd-submit');

  const showErr = (msg) => {
    errEl.innerText = msg;
    errEl.classList.remove('hidden');
  };
  errEl.classList.add('hidden');

  if (!oldPassword) return showErr('请输入当前密码');
  if (newPassword.length < 6) return showErr('新密码长度至少需要 6 位');
  if (newPassword.length > 128) return showErr('新密码长度不能超过 128 位');
  if (newPassword !== confirmPassword) return showErr('两次输入的新密码不一致，请核对');
  if (newPassword === oldPassword) return showErr('新密码不能与当前密码相同');

  return withBusy('btn-pwd-submit', async () => {
    const res = await fetchJson('/api/auth/password', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        old_password: oldPassword,
        new_password: newPassword,
        confirm_password: confirmPassword
      })
    }, { skipAuthHandling: true, timeout: 25000 });
    if (res && res.status === 401) {
      closePasswordModal();
      handleAuthRequired(true);
      return;
    }
    if (res && res.ok) {
      const loginPassEl = document.getElementById('login-pass');
      if (loginPassEl) loginPassEl.value = '';
      closePasswordModal();
      showToast(res.msg || '面板与 SSH 系统密码已同步更新');
    } else {
      showErr((res && (res.error || res.detail)) || '修改密码失败');
    }
  }, '正在同步修改...', 'auth.password');
}

function _getOverviewPollIntervalMs() {
  return currentActiveTab === 'overview' ? 5000 : 15000;
}

function _scheduleOverviewPoll(delayMs) {
  if (pollTimer) {
    clearTimeout(pollTimer);
    pollTimer = null;
  }
  if (!isAuthed || document.hidden) return;
  const wait = delayMs !== undefined ? delayMs : _getOverviewPollIntervalMs();
  pollTimer = setTimeout(async () => {
    pollTimer = null;
    if (!isAuthed || document.hidden) return;
    await fetchOverview(false);
    if (isAuthed && !document.hidden && !pollTimer) {
      _scheduleOverviewPoll(_getOverviewPollIntervalMs());
    }
  }, wait);
}

function _scheduleNetPoll(delayMs = 1500) {
  if (netTimer) {
    clearTimeout(netTimer);
    netTimer = null;
  }
  if (!isAuthed || document.hidden || currentActiveTab !== 'overview') return;
  netTimer = setTimeout(async () => {
    netTimer = null;
    if (!isAuthed || document.hidden || currentActiveTab !== 'overview') return;
    await fetchRealtimeNet();
    if (isAuthed && !document.hidden && currentActiveTab === 'overview' && !netTimer) {
      _scheduleNetPoll(1500);
    }
  }, delayMs);
}

function startPolling() {
  if (!pollTimer) {
    _scheduleOverviewPoll(_getOverviewPollIntervalMs());
  }
  if (!netTimer && currentActiveTab === 'overview') {
    _scheduleNetPoll(1500);
  }
}

function stopPolling() {
  if (pollTimer) {
    clearTimeout(pollTimer);
    pollTimer = null;
  }
  if (netTimer) {
    clearTimeout(netTimer);
    netTimer = null;
  }
}

// 页面可见性自适应暂停/恢复轮询（省电防发热）
document.addEventListener('visibilitychange', () => {
  if (document.hidden) {
    stopPolling();
    _managedPolls.forEach(entry => {
      if (entry.timer) {
        clearTimeout(entry.timer);
        entry.timer = null;
        entry.pausedByHidden = true;
      }
    });
  } else if (isAuthed) {
    fetchOverview();
    if (currentActiveTab === 'overview') {
      fetchRealtimeNet();
      requestAnimationFrame(renderTrafficChart);
    }
    startPolling();
    _managedPolls.forEach(entry => {
      if (typeof entry.wake === 'function') entry.wake();
    });
  }
});

// Tab 切换逻辑
function switchTab(tabId) {
  currentActiveTab = tabId || 'overview';
  document.querySelectorAll('.tab-panel').forEach(p => p.classList.add('hidden'));
  document.querySelectorAll('.tab-btn').forEach(b => {
    b.classList.remove('nav-tab-active');
    b.classList.add('text-slate-400');
  });

  const activePanel = document.getElementById(`panel-${tabId}`);
  if (activePanel) activePanel.classList.remove('hidden');

  const activeBtn = document.querySelector(`[data-tab="${tabId}"]`);
  if (activeBtn) {
    activeBtn.classList.add('nav-tab-active');
    activeBtn.classList.remove('text-slate-400');
  }

  if (isAuthed && !document.hidden) {
    _scheduleOverviewPoll(_getOverviewPollIntervalMs());
    if (tabId === 'overview') {
      fetchRealtimeNet();
      _scheduleNetPoll(1500);
    } else if (netTimer) {
      clearTimeout(netTimer);
      netTimer = null;
    }
  }

  if (tabId === 'overview') requestAnimationFrame(renderTrafficChart);
  if (tabId === 'network') loadNetworkTab();
  if (tabId === 'esim') {
    loadEsimOverview(false);
    loadVowifiStatus(false);
    loadCommPushConfig();
    loadVowifiMessages(false);
  } else if (typeof stopVowifiPolling === 'function') {
    stopVowifiPolling();
  }
  if (tabId === 'sms') loadSmsTab();
  if (tabId === 'at') loadAtHistory();
  if (tabId === 'traffic') loadTrafficStats();
  if (tabId === 'wifi') loadWifiTab();
  if (tabId === 'vpn') loadFullVpnData();
  if (tabId === 'power') loadPowerTab();
  if (tabId === 'system') { fetchSysLogs(); checkBluetoothStatus(); loadLogStatus(); loadSysTab(); }
}

// 格式化函数
function formatBytes(bytes) {
  if (!bytes || bytes <= 0) return '0 B';
  const k = 1024, units = ['B', 'KB', 'MB', 'GB', 'TB'];
  const i = Math.floor(Math.log(bytes) / Math.log(k));
  return (bytes / Math.pow(k, i)).toFixed(i >= 2 ? 2 : 1) + ' ' + units[i];
}

function formatUptime(seconds) {
  const d = Math.floor(seconds / 86400);
  const h = Math.floor((seconds % 86400) / 3600);
  const m = Math.floor((seconds % 3600) / 60);
  return `${d}天 ${h}小时 ${m}分钟`;
}

// 概览数据与实时波形
let lastRx = 0, lastTx = 0, lastTime = Date.now();
let rxHistory = new Array(25).fill(0);
let txHistory = new Array(25).fill(0);
let _hasRealtimeSample = false;
let _throughputSampleCount = 0;

async function fetchOverview(manual = false) {
  if (!isAuthed) return;
  if (_overviewInFlight) return;
  _overviewInFlight = true;
  let data = null;
  try {
    data = await apiCall('overview');
  } finally {
    _overviewInFlight = false;
  }
  if (data && data.ok) {
    if (data.device) document.getElementById('top-dev-name').innerText = data.device.toUpperCase();
    if (data.hostname) document.getElementById('top-host').innerText = data.hostname;
    const elTopIp = document.getElementById('top-ip');
    if (elTopIp) {
      elTopIp.innerText = data.tailscale_ip || data.mgmt_ip || data.lan_ip || window.location.hostname || '--';
    }

    const curVer = data.system_version || data.release || '--';
    const elCurVer = document.getElementById('upd-cur-ver');
    if (elCurVer) elCurVer.innerText = curVer;
    if (data.kernel) {
      const elCurKernel = document.getElementById('upd-cur-kernel');
      if (elCurKernel) elCurKernel.innerText = data.kernel.split('-')[0] + ' (Stable 稳定版)';
    }

    const sig = data.signal || {};
    const qos = data.cellular_qos || {};
    const opName = qos.operator_name || (sig.operator === '46000' ? '中国移动' : (sig.operator === '46001' ? '中国联通' : (sig.operator === '46011' ? '中国电信' : (sig.operator || '--'))));
    const ratStr = qos.rat || sig.rat || '--';
    const bandStr = qos.band || sig.band || '--';
    const qciStr = (qos.qci !== undefined && qos.qci !== null && qos.qci !== '') ? ('QCI: ' + qos.qci) : '--';
    const dlRate = qos.dl_rate_str || '--';
    const ulRate = qos.ul_rate_str || '--';
    const rawRsrp = (qos.rsrp !== undefined && qos.rsrp !== null && qos.rsrp !== '') ? qos.rsrp : ((sig.rsrp !== undefined && sig.rsrp !== null && sig.rsrp !== '') ? sig.rsrp : null);
    const rawRsrq = (qos.rsrq !== undefined && qos.rsrq !== null && qos.rsrq !== '') ? qos.rsrq : ((sig.rsrq !== undefined && sig.rsrq !== null && sig.rsrq !== '') ? sig.rsrq : null);
    const rawSinr = (qos.sinr !== undefined && qos.sinr !== null && qos.sinr !== '') ? qos.sinr : ((sig.sinr !== undefined && sig.sinr !== null && sig.sinr !== '') ? sig.sinr : null);
    const rsrpStr = rawRsrp !== null ? (rawRsrp + ' dBm') : '--';
    const rsrqStr = rawRsrq !== null ? (rawRsrq + ' dB') : '--';
    const sinrStr = rawSinr !== null ? (rawSinr + ' dB') : '--';

    // 1. 概览卡片更新
    const elOvOp = document.getElementById('ov-operator');
    if (elOvOp) elOvOp.innerText = opName;
    const elOvRat = document.getElementById('ov-rat');
    if (elOvRat) elOvRat.innerText = ratStr;
    const elOvBand = document.getElementById('ov-band');
    if (elOvBand) elOvBand.innerText = bandStr;
    const elOvQci = document.getElementById('ov-qci');
    if (elOvQci) elOvQci.innerText = qciStr;
    const elOvDl = document.getElementById('ov-dl-rate');
    if (elOvDl) elOvDl.innerText = dlRate;
    const elOvUl = document.getElementById('ov-ul-rate');
    if (elOvUl) elOvUl.innerText = ulRate;
    const elOvRsrp = document.getElementById('ov-rsrp');
    if (elOvRsrp) elOvRsrp.innerText = rsrpStr;
    const elOvSinr = document.getElementById('ov-sinr');
    if (elOvSinr) elOvSinr.innerText = sinrStr;
    const elOvRsrq = document.getElementById('ov-rsrq');
    if (elOvRsrq) elOvRsrq.innerText = rsrqStr;

    // 2. 移动网络卡片更新
    const elNetOpName = document.getElementById('net-operator-name');
    if (elNetOpName) elNetOpName.innerText = opName;
    const elNetRatBadge = document.getElementById('net-rat-badge');
    if (elNetRatBadge) elNetRatBadge.innerText = ratStr;
    const elNetBandBadge = document.getElementById('net-band-badge');
    if (elNetBandBadge) elNetBandBadge.innerText = bandStr;
    const elNetQci = document.getElementById('net-qci');
    if (elNetQci) elNetQci.innerText = qciStr;
    const elNetDl = document.getElementById('net-dl-rate');
    if (elNetDl) elNetDl.innerText = dlRate;
    const elNetUl = document.getElementById('net-ul-rate');
    if (elNetUl) elNetUl.innerText = ulRate;
    const elNetRsrp = document.getElementById('net-rsrp-val');
    if (elNetRsrp) elNetRsrp.innerText = rsrpStr;
    const elNetSinr = document.getElementById('net-sinr-val');
    if (elNetSinr) elNetSinr.innerText = sinrStr;
    const elNetRsrq = document.getElementById('net-rsrq-val');
    if (elNetRsrq) elNetRsrq.innerText = rsrqStr;

    // 信号格动态显示 (无读数时置为 0 格中性条，不伪造默认格数)
    const rsrpNum = rawRsrp !== null ? parseInt(rawRsrp, 10) : NaN;
    let activeBars = 0;
    if (!Number.isNaN(rsrpNum)) {
      if (rsrpNum >= -80) activeBars = 5;
      else if (rsrpNum >= -90) activeBars = 4;
      else if (rsrpNum >= -100) activeBars = 3;
      else if (rsrpNum >= -112) activeBars = 2;
      else activeBars = 1;
    }

    const updateBars = (containerId) => {
      const container = document.getElementById(containerId);
      if (container && container.children) {
        Array.from(container.children).forEach((bar, idx) => {
          if (idx < activeBars) {
            bar.className = bar.className.replace('bg-slate-700', 'bg-cyan-400');
          } else {
            bar.className = bar.className.replace('bg-cyan-400', 'bg-slate-700');
          }
        });
      }
    };
    updateBars('sig-bars');
    updateBars('net-sig-bars');

    if (data.data || data.cellular_ip) {
      const cell = data.cellular_ip || {};
      const dData = data.data || {};
      const localIpv4 = cell.ipv4 || (dData.address ? dData.address.split('/')[0] : '') || dData.ipv4 || '';
      const pubIpv4 = cell.public_ipv4 || dData.public_ipv4 || '';
      const ipv4Display = pubIpv4 || localIpv4 || '--';
      const ipv6Val = cell.ipv6 || dData.ipv6 || '--';

      const elOvIpv4 = document.getElementById('ov-cell-ipv4');
      if (elOvIpv4) {
        elOvIpv4.innerText = ipv4Display;
        if (pubIpv4 && localIpv4 && pubIpv4 !== localIpv4) {
          elOvIpv4.title = `公网出口 IP: ${pubIpv4} (蜂窝内网: ${localIpv4})`;
        }
      }
      const elOvIpv6 = document.getElementById('ov-cell-ipv6');
      if (elOvIpv6) elOvIpv6.innerText = ipv6Val;

      const netIp = document.getElementById('net-ip');
      if (netIp) netIp.innerText = ipv4Display;
      const netLocalIp = document.getElementById('net-local-ip');
      if (netLocalIp) netLocalIp.innerText = localIpv4 || '--';
      const netIpv6 = document.getElementById('net-ipv6');
      if (netIpv6) netIpv6.innerText = ipv6Val;

      const netIface = document.getElementById('net-iface');
      if (netIface) netIface.innerText = cell.iface || dData.iface || '--';
      const netOp = document.getElementById('net-op');
      if (netOp) netOp.innerText = sig.operator ? (sig.operator + (opName !== '--' ? ' (' + opName + ')' : '')) : opName;
    }

    // 实时吞吐率更新：当 /api/realtime_net 活跃时仅由其驱动等间隔采样，避免 overview 混入不同周期样本
    const seedOnly = !_hasRealtimeSample && _throughputSampleCount === 0;
    if (data.realtime) {
      if (seedOnly) {
        updateThroughput(data.realtime.rx_rate || 0, data.realtime.tx_rate || 0, true);
      } else if (!netTimer) {
        updateThroughput(data.realtime.rx_rate || 0, data.realtime.tx_rate || 0, false);
      }
    } else {
      const tr = (data.traffic && data.traffic.today) ? data.traffic.today : null;
      if (tr) {
        const now = Date.now();
        const dt = (now - lastTime) / 1000;
        if (lastRx > 0 && dt > 0) {
          const rxRate = Math.max(0, (tr.rx - lastRx) / dt);
          const txRate = Math.max(0, (tr.tx - lastTx) / dt);
          if (seedOnly) updateThroughput(rxRate, txRate, true);
          else if (!netTimer) updateThroughput(rxRate, txRate, false);
        }
        lastRx = tr.rx;
        lastTx = tr.tx;
        lastTime = now;
      }
    }

    if (data.traffic) {
      if (data.traffic.today) {
        document.getElementById('ov-today-traffic').innerText = formatBytes((data.traffic.today.rx || 0) + (data.traffic.today.tx || 0));
      }
      if (data.traffic.cycle) {
        const usedBytes = Number(data.traffic.cycle.used || 0);
        document.getElementById('ov-cycle-traffic').innerText = formatBytes(usedBytes);
        document.getElementById('ov-days-left').innerText = (data.traffic.cycle.days_left || 0) + ' 天';
        const capBytes = Number((data.traffic.cap && data.traffic.cap.bytes) || 0);
        const warnPct = Number((data.traffic.cap && data.traffic.cap.warn) || 80);
        const quotaWrap = document.getElementById('ov-quota-bar-wrap');
        const quotaPct = document.getElementById('ov-quota-pct');
        const quotaBar = document.getElementById('ov-quota-bar');
        const alertBanner = document.getElementById('ov-traffic-alert-banner');
        const alertTitle = document.getElementById('ov-traffic-alert-title');
        const alertDesc = document.getElementById('ov-traffic-alert-desc');
        const alertIcon = document.getElementById('ov-traffic-alert-icon');
        if (quotaWrap && quotaPct && quotaBar) {
          if (capBytes > 0) {
            const rawPct = Math.round((usedBytes / capBytes) * 100);
            const pct = Math.min(100, rawPct);
            quotaWrap.classList.remove('hidden');
            quotaPct.innerText = `${rawPct}% (${formatBytes(usedBytes)} / ${formatBytes(capBytes)})`;
            quotaBar.style.width = `${pct}%`;
            quotaBar.className = rawPct >= 95
              ? 'h-full bg-rose-500 rounded-full transition-all'
              : (rawPct >= warnPct ? 'h-full bg-amber-500 rounded-full transition-all' : 'h-full bg-emerald-400 rounded-full transition-all');
            if (alertBanner && alertTitle && alertDesc) {
              if (rawPct >= warnPct) {
                alertBanner.classList.remove('hidden');
                if (rawPct >= 100) {
                  alertBanner.className = 'p-3.5 rounded-2xl bg-rose-500/15 border border-rose-500/40 flex flex-col sm:flex-row sm:items-center justify-between gap-2 text-xs';
                  if (alertIcon) alertIcon.innerText = '🚨';
                  alertTitle.className = 'font-bold text-rose-300';
                  alertTitle.innerText = `月度流量已达上限 (${rawPct}%)`;
                } else {
                  alertBanner.className = 'p-3.5 rounded-2xl bg-amber-500/15 border border-amber-500/40 flex flex-col sm:flex-row sm:items-center justify-between gap-2 text-xs';
                  if (alertIcon) alertIcon.innerText = '⚠️';
                  alertTitle.className = 'font-bold text-amber-300';
                  alertTitle.innerText = `月度流量配额预警：已达 ${rawPct}% (预警线 ${warnPct}%)`;
                }
                alertDesc.innerText = `本计费周期已用 ${formatBytes(usedBytes)} / 限额 ${formatBytes(capBytes)}，距离结算重置还剩 ${data.traffic.cycle.days_left || 0} 天`;
              } else {
                alertBanner.classList.add('hidden');
              }
            }
          } else {
            quotaWrap.classList.add('hidden');
            if (alertBanner) alertBanner.classList.add('hidden');
          }
        }
      }
    }

    const batDet = data.battery_details || {};
    const rawBatCap = (batDet.capacity !== undefined && batDet.capacity !== null)
      ? Number(batDet.capacity)
      : ((data.battery && data.battery.capacity !== undefined && data.battery.capacity !== null) ? Number(data.battery.capacity) : null);
    const hasBatCap = rawBatCap !== null && Number.isFinite(rawBatCap);
    const rawBatVolt = (batDet.voltage_v !== undefined && batDet.voltage_v !== null)
      ? Number(batDet.voltage_v)
      : ((data.battery && data.battery.voltage_uv) ? (Number(data.battery.voltage_uv) / 1000000) : null);
    const hasBatVolt = rawBatVolt !== null && Number.isFinite(rawBatVolt) && rawBatVolt > 0;

    const elOvBatCap = document.getElementById('ov-bat-cap');
    if (elOvBatCap) elOvBatCap.innerText = hasBatCap ? (rawBatCap + '%') : '--';
    const elOvBatBar = document.getElementById('ov-bat-bar');
    if (elOvBatBar) elOvBatBar.style.width = hasBatCap ? (Math.max(0, Math.min(100, rawBatCap)) + '%') : '0%';
    const elOvBatVolt = document.getElementById('ov-bat-volt');
    if (elOvBatVolt) elOvBatVolt.innerText = hasBatVolt ? (rawBatVolt.toFixed(2) + ' V') : '--';
    const elOvBatTemp = document.getElementById('ov-bat-temp');
    if (elOvBatTemp) {
      elOvBatTemp.innerText = (batDet.temp_c !== undefined && batDet.temp_c !== null && Number.isFinite(Number(batDet.temp_c)))
        ? (Number(batDet.temp_c).toFixed(1) + '°C')
        : '--';
    }

    renderBatteryStatus(batDet, 'ov');
    const elBatPlugged = document.getElementById('ov-bat-plugged');
    if (elBatPlugged) {
      elBatPlugged.innerText = batDet.plugged === true ? (batDet.charging ? 'Type-C 充电中' : 'Type-C 供电中') : (batDet.plugged === false ? '纯电池运行' : '供电来源未知');
    }

    const thm = data.thermal_details || (batDet && batDet.thermal) || null;
    if (thm) {
      const rawSocTemp = (thm.soc !== undefined && thm.soc !== null)
        ? Number(thm.soc)
        : ((thm.max_temp !== undefined && thm.max_temp !== null) ? Number(thm.max_temp) : null);
      const hasSocTemp = rawSocTemp !== null && Number.isFinite(rawSocTemp);
      const elOvTemp = document.getElementById('ov-temp');
      if (elOvTemp) elOvTemp.innerText = hasSocTemp ? (rawSocTemp.toFixed(1) + '°C') : '--';
      const elOvTempBar = document.getElementById('ov-temp-bar');
      if (elOvTempBar) {
        elOvTempBar.style.width = hasSocTemp ? (Math.min(100, Math.max(12, (rawSocTemp / 85) * 100)) + '%') : '0%';
      }
      if (document.getElementById('ov-temp-board')) {
        document.getElementById('ov-temp-board').innerText = (thm.board !== undefined && thm.board !== null) ? (Number(thm.board).toFixed(1) + '°C') : '--';
      }
      if (document.getElementById('ov-temp-cpu')) {
        document.getElementById('ov-temp-cpu').innerText = (thm.cpu_big !== undefined && thm.cpu_big !== null) ? (Number(thm.cpu_big).toFixed(1) + '°C') : '--';
      }
      if (document.getElementById('ov-temp-modem')) {
        document.getElementById('ov-temp-modem').innerText = (thm.modem !== undefined && thm.modem !== null) ? (Number(thm.modem).toFixed(1) + '°C') : '--';
      }
      if (document.getElementById('ov-temp-pa')) {
        document.getElementById('ov-temp-pa').innerText = (thm.pa !== undefined && thm.pa !== null) ? (Number(thm.pa).toFixed(1) + '°C') : '--';
      }
      if (document.getElementById('ov-temp-bat')) {
        document.getElementById('ov-temp-bat').innerText = (thm.battery !== undefined && thm.battery !== null) ? (Number(thm.battery).toFixed(1) + '°C') : '--';
      }
      const tBadge = document.getElementById('ov-temp-badge');
      if (tBadge) {
        if (!hasSocTemp && !thm.level_text) {
          tBadge.innerText = '--';
          tBadge.className = 'text-[10px] text-slate-400 font-semibold px-2 py-0.5 bg-slate-800 border border-slate-700 rounded-full';
        } else {
          tBadge.innerText = thm.level_text || '正常';
          if (thm.level === 'cool' || thm.level === 'normal') {
            tBadge.className = 'text-[10px] text-emerald-400 font-semibold px-2 py-0.5 bg-emerald-500/15 border border-emerald-500/30 rounded-full';
          } else if (thm.level === 'warm') {
            tBadge.className = 'text-[10px] text-amber-400 font-semibold px-2 py-0.5 bg-amber-500/15 border border-amber-500/30 rounded-full';
          } else if (thm.level) {
            tBadge.className = 'text-[10px] text-rose-400 font-semibold px-2 py-0.5 bg-rose-500/15 border border-rose-500/30 rounded-full animate-pulse';
          } else {
            tBadge.className = 'text-[10px] text-slate-300 font-semibold px-2 py-0.5 bg-slate-800 border border-slate-700 rounded-full';
          }
        }
      }
    } else if (data.temperatures && data.temperatures.length) {
      const validTemps = data.temperatures
        .map(t => (t && t.millicelsius !== undefined && t.millicelsius !== null) ? Number(t.millicelsius) : NaN)
        .filter(v => Number.isFinite(v));
      if (validTemps.length) {
        const maxTemp = Math.max(...validTemps) / 1000;
        document.getElementById('ov-temp').innerText = maxTemp.toFixed(1) + '°C';
        document.getElementById('ov-temp-bar').style.width = Math.min(100, Math.max(10, (maxTemp / 90) * 100)) + '%';
      } else {
        document.getElementById('ov-temp').innerText = '--';
        document.getElementById('ov-temp-bar').style.width = '0%';
      }
    } else {
      const elOvTemp = document.getElementById('ov-temp');
      const elOvTempBar = document.getElementById('ov-temp-bar');
      if (elOvTemp) elOvTemp.innerText = '--';
      if (elOvTempBar) elOvTempBar.style.width = '0%';
    }

    if (data.memory) {
      const totalM = (data.memory.total_kb / 1024 / 1024).toFixed(1);
      const availM = (data.memory.avail_kb / 1024 / 1024).toFixed(1);
      const usedPct = Math.round((1 - (data.memory.avail_kb / data.memory.total_kb)) * 100);
      document.getElementById('ov-ram-txt').innerText = `${availM}G 剩余 / ${totalM}G`;
      document.getElementById('ov-ram-bar').style.width = `${usedPct}%`;
    }
    if (data.storage && data.storage.root) {
      const sz = (data.storage.root.size / 1024 / 1024).toFixed(1);
      const av = (data.storage.root.avail / 1024 / 1024).toFixed(1);
      const pct = Math.round((data.storage.root.used / data.storage.root.size) * 100);
      document.getElementById('ov-disk-txt').innerText = `${av}G 剩余 / ${sz}G`;
      document.getElementById('ov-disk-bar').style.width = `${pct}%`;
    }

    if (data.wifi_clients_count !== undefined) {
      const elCount = document.getElementById('nav-wifi-count');
      if (elCount) {
        if (data.wifi_clients_count > 0) {
          elCount.innerText = data.wifi_clients_count;
          elCount.classList.remove('hidden');
        } else {
          elCount.classList.add('hidden');
        }
      }
    }

    if (data.uptime) document.getElementById('ov-uptime').innerText = '已连续运行: ' + formatUptime(data.uptime);
    if (manual) showToast('数据已更新');
  }
}

function updateThroughput(rxRate, txRate, pushSample = true) {
  const rxEl = document.getElementById('ov-rx-speed');
  const txEl = document.getElementById('ov-tx-speed');
  if (rxEl) rxEl.innerText = formatBytes(rxRate) + '/s';
  if (txEl) txEl.innerText = formatBytes(txRate) + '/s';
  const curRxEl = document.getElementById('chart-cur-rx');
  const curTxEl = document.getElementById('chart-cur-tx');
  if (curRxEl) curRxEl.innerText = formatBytes(rxRate) + '/s';
  if (curTxEl) curTxEl.innerText = formatBytes(txRate) + '/s';

  if (pushSample) {
    rxHistory.shift();
    rxHistory.push(rxRate);
    txHistory.shift();
    txHistory.push(txRate);
    _throughputSampleCount += 1;
    requestAnimationFrame(renderTrafficChart);
  }
}

async function fetchRealtimeNet() {
  if (!isAuthed || document.hidden || _netInFlight) return;
  const ovPanel = document.getElementById('panel-overview');
  if (ovPanel && ovPanel.classList.contains('hidden')) return;
  _netInFlight = true;
  try {
    const res = await fetchJson('/api/realtime_net', {}, { timeout: 8000 });
    if (res && res.ok) {
      _hasRealtimeSample = true;
      updateThroughput(res.rx_rate || 0, res.tx_rate || 0, true);
    }
  } finally {
    _netInFlight = false;
  }
}
const pollRealtimeNet = fetchRealtimeNet;

async function dropSystemCaches() {
  showToast('正在释放 Linux 内核 PageCache 缓存...');
  const res = await apiCall('system.drop_caches');
  if (res && res.ok) {
    showToast(res.msg || '内核缓存已释放');
    fetchOverview(false);
  } else {
    showToast('释放失败: ' + ((res && res.error) || ''), false);
  }
}

const canvas = document.getElementById('trafficCanvas');
const ctx = canvas ? canvas.getContext('2d') : null;
let displayedScale = 8 * 1024; // 动态平滑量程基准
let _lastCanvasW = 0, _lastCanvasH = 0, _lastCanvasDpr = 0;

function renderTrafficChart() {
  if (!isAuthed || document.hidden || !ctx || !canvas) return;
  const ovPanel = document.getElementById('panel-overview');
  if (ovPanel && ovPanel.classList.contains('hidden')) return;
  const w = canvas.parentElement.clientWidth;
  const h = canvas.parentElement.clientHeight;
  if (!w || !h) return;
  const dpr = window.devicePixelRatio || 1;
  if (w !== _lastCanvasW || h !== _lastCanvasH || dpr !== _lastCanvasDpr) {
    canvas.width = Math.round(w * dpr);
    canvas.height = Math.round(h * dpr);
    _lastCanvasW = w;
    _lastCanvasH = h;
    _lastCanvasDpr = dpr;
  }
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  ctx.clearRect(0, 0, w, h);

  // 自适应量程计算：以窗口内最大吞吐为准，辅以 1.35 倍裕度，最低保底 3.5KB/s（即使仅 1KB/s 也能充满 40% 屏幕高度）
  const currentPeak = Math.max(...rxHistory, ...txHistory, 500);
  const targetScale = Math.max(3.5 * 1024, currentPeak * 1.35);
  displayedScale += (targetScale - displayedScale) * 0.18; // 柔和插值

  const badge = document.getElementById('chart-scale-badge');
  if (badge) {
    badge.innerText = `量程: 0 ~ ${formatBytes(displayedScale)}/s (自适应)`;
  }

  // 绘制 3 条水平参考虚线与右侧标尺数值
  const levels = [
    { pct: 0.15, label: formatBytes(displayedScale) + '/s' },
    { pct: 0.50, label: formatBytes(displayedScale * 0.5) + '/s' },
    { pct: 0.80, label: formatBytes(displayedScale * 0.2) + '/s' }
  ];

  levels.forEach(lvl => {
    const y = h * lvl.pct;
    ctx.beginPath();
    ctx.strokeStyle = "rgba(255, 255, 255, 0.08)";
    ctx.setLineDash([4, 6]);
    ctx.lineWidth = 1;
    ctx.moveTo(0, y);
    ctx.lineTo(w, y);
    ctx.stroke();
    ctx.setLineDash([]);

    // 右侧标尺数值标签
    ctx.font = "10px monospace";
    ctx.fillStyle = "rgba(148, 163, 184, 0.8)";
    ctx.textAlign = "right";
    ctx.fillText(lvl.label, w - 8, y - 4);
  });

  // 底部 0 刻度基线
  ctx.beginPath();
  ctx.strokeStyle = "rgba(255, 255, 255, 0.18)";
  ctx.lineWidth = 1.5;
  ctx.moveTo(0, h - 6);
  ctx.lineTo(w, h - 6);
  ctx.stroke();

  // 平滑贝塞尔曲线与区域霓虹发光绘制函数
  function drawSpline(data, strokeColor, fillColor, glowColor) {
    ctx.save();
    const step = w / (data.length - 1);
    const points = data.map((v, i) => ({
      x: i * step,
      y: Math.max(10, Math.min(h - 6, h - (v / displayedScale) * (h - 26) - 6))
    }));

    // 1. 区域平滑渐变填充
    ctx.beginPath();
    ctx.moveTo(points[0].x, points[0].y);
    for (let i = 0; i < points.length - 1; i++) {
      const p0 = points[i];
      const p1 = points[i + 1];
      const cpx = (p0.x + p1.x) / 2;
      ctx.bezierCurveTo(cpx, p0.y, cpx, p1.y, p1.x, p1.y);
    }
    ctx.lineTo(w, h - 6);
    ctx.lineTo(0, h - 6);
    ctx.closePath();

    const grad = ctx.createLinearGradient(0, 0, 0, h);
    grad.addColorStop(0, fillColor);
    grad.addColorStop(1, "rgba(0, 0, 0, 0)");
    ctx.fillStyle = grad;
    ctx.fill();

    // 2. 霓虹发光线条
    ctx.beginPath();
    ctx.moveTo(points[0].x, points[0].y);
    for (let i = 0; i < points.length - 1; i++) {
      const p0 = points[i];
      const p1 = points[i + 1];
      const cpx = (p0.x + p1.x) / 2;
      ctx.bezierCurveTo(cpx, p0.y, cpx, p1.y, p1.x, p1.y);
    }
    ctx.strokeStyle = glowColor;
    ctx.globalAlpha = 0.22;
    ctx.lineWidth = 7;
    ctx.stroke();
    ctx.globalAlpha = 1;
    ctx.strokeStyle = strokeColor;
    ctx.lineWidth = 2.5;
    ctx.stroke();

    // 3. 最新数据点（右侧端点）绘制轻量双环高亮（零 shadowBlur 卷积开销）
    const lastPt = points[points.length - 1];
    ctx.beginPath();
    ctx.arc(lastPt.x - 2, lastPt.y, 7, 0, Math.PI * 2);
    ctx.fillStyle = fillColor;
    ctx.fill();
    ctx.beginPath();
    ctx.arc(lastPt.x - 2, lastPt.y, 3.5, 0, Math.PI * 2);
    ctx.fillStyle = strokeColor;
    ctx.fill();

    ctx.restore();
  }

  // 绘制下行（高亮青色）与上行（高亮紫色）
  drawSpline(rxHistory, "#22d3ee", "rgba(34, 211, 238, 0.35)", "rgba(34, 211, 238, 0.9)");
  drawSpline(txHistory, "#c084fc", "rgba(192, 132, 252, 0.25)", "rgba(192, 132, 252, 0.9)");
}

// =========================================================================
// VPN 全套逻辑实现
// =========================================================================
let currentVpnProfileId = 'mihomo';
let currentVpnNodesData = null;
let vpnEnabledState = false;
let vpnKillswitchState = false;

function switchVpnSubTab(subId) {
  document.querySelectorAll('.vpn-sub-panel').forEach(p => p.classList.add('hidden'));
  document.querySelectorAll('.vpn-subtab').forEach(b => {
    b.classList.remove('subtab-active');
    b.classList.add('bg-slate-900', 'text-slate-400');
  });

  const p = document.getElementById(`vpn-sub-${subId}`);
  if (p) p.classList.remove('hidden');

  const b = document.querySelector(`[data-sub="${subId}"]`);
  if (b) {
    b.classList.add('subtab-active');
    b.classList.remove('bg-slate-900', 'text-slate-400');
  }

  if (subId === 'subs') loadVpnSubs();
  if (subId === 'profiles') loadVpnProfiles();
  if (subId === 'engines') loadVpnEngines();
  if (subId === 'logs') fetchVpnLogs();
}

async function loadFullVpnData() {
  const res = await apiCall('vpn.status');
  if (res && res.status) {
    const s = res.status;
    const enabled = !!s.enabled;
    const running = !!s.running;
    vpnEnabledState = enabled;

    document.getElementById('vpn-active-badge').innerText = running ? '已连接 · 运行中' : (enabled ? '正在连接...' : '服务已停止');
    document.getElementById('vpn-active-badge').className = running
      ? 'px-2 py-0.5 rounded text-[11px] font-bold bg-emerald-500/10 text-emerald-400 border border-emerald-500/20'
      : 'px-2 py-0.5 rounded text-[11px] font-bold bg-slate-800 text-slate-400 border border-slate-700';

    const toggleBtn = document.getElementById('btn-vpn-main-toggle');
    toggleBtn.innerText = enabled ? '停止 VPN' : '启动 VPN';
    toggleBtn.className = enabled
      ? 'px-3.5 py-1.5 bg-rose-500/10 hover:bg-rose-500/20 text-rose-400 border border-rose-500/20 rounded-xl text-xs font-semibold transition'
      : 'px-3.5 py-1.5 bg-emerald-500 hover:bg-emerald-400 text-black rounded-xl text-xs font-bold transition';

    const ks = s.kill_switch || {};
    vpnKillswitchState = !!ks.setting;
    document.getElementById('btn-vpn-ks').innerText = '断网保护: ' + (ks.setting ? '开启' : '关闭');

    if (s.profile) {
      currentVpnProfileId = s.profile.id;
      document.getElementById('vpn-cur-profile').innerText = (s.profile.name || s.profile.id) + ' (' + (s.profile.type || 'mihomo') + ')';
    }
    if (s.engine) {
      document.getElementById('vpn-engine-name').innerText = typeof s.engine === 'object' ? s.engine.name : s.engine;
    }
    if (s.tunnel) {
      document.getElementById('vpn-tunnel-status').innerText = (s.tunnel.iface || 'tun') + (s.tunnel.up ? ' (UP)' : ' (DOWN)');
    }
    if (s.exit_ip) {
      document.getElementById('vpn-exit-ip').innerText = s.exit_ip;
    }

    // 填充 Profiles 下拉框
    const profRes = await apiCall('vpn.profiles');
    if (profRes && profRes.profiles) {
      const select = document.getElementById('vpn-select-profile');
      select.innerHTML = profRes.profiles.map(p =>
        `<option value="${escapeHtml(p.id)}" ${p.id === currentVpnProfileId ? 'selected' : ''}>${escapeHtml(p.name || p.id)} (${escapeHtml(p.type)})</option>`
      ).join('');
    }

    // 加载节点
    loadVpnNodes(currentVpnProfileId);
  }
}

function syncGroupSelectOptions(groups) {
  const bindSel = document.getElementById('bind-dev-group');
  if (!bindSel || !groups || !groups.length) return;
  const curVal = bindSel.value;
  const opts = groups.map(g => `<option value="${escapeHtml(g.name)}">🚀 ${escapeHtml(g.name)} (${Math.max(0, (g.nodes || []).length - 1)} 节点)</option>`);
  opts.push('<option value="DIRECT">⚡ 纯直连 (DIRECT 不经过代理)</option>');
  bindSel.innerHTML = opts.join('');
  if (curVal && (curVal === 'DIRECT' || groups.some(g => g.name === curVal))) {
    bindSel.value = curVal;
  }
}

let _vpnNodesReqSeq = 0;

async function loadVpnNodes(profileId) {
  const reqSeq = ++_vpnNodesReqSeq;
  const tbody = document.getElementById('vpn-nodes-tbody');
  const groupSelect = document.getElementById('vpn-select-group');
  const prevGroup = groupSelect ? groupSelect.value : '';
  tbody.innerHTML = '<tr><td colspan="4" class="py-6 text-center text-slate-500 font-sans">正在加载代理节点与策略组...</td></tr>';

  const res = await apiCall('vpn.nodes', { id: profileId || 'mihomo' });
  if (reqSeq !== _vpnNodesReqSeq) return;
  if (res && res.ok && res.groups && res.groups.length) {
    currentVpnNodesData = res;
    if (groupSelect) {
      groupSelect.innerHTML = res.groups.map(g => {
        return `<option value="${escapeHtml(g.name)}">🚀 ${escapeHtml(g.name)} (${g.nodes.length}个节点)</option>`;
      }).join('');
      if (prevGroup && res.groups.some(g => g.name === prevGroup)) {
        groupSelect.value = prevGroup;
      }
    }
    syncGroupSelectOptions(res.groups);
    updateDualGroupSummary(res);
    renderNodesForCurrentGroup();
  } else {
    tbody.innerHTML = `<tr><td colspan="4" class="py-6 text-center text-slate-400 font-sans">${escapeHtml((res && (res.error || res.detail)) || '暂无可用节点，请先在「订阅管理」中添加订阅链接')}</td></tr>`;
  }
}

function updateDualGroupSummary(res) {
  const grid = document.getElementById('vpn-groups-summary-grid');
  if (!grid || !res || !res.groups) return;
  const groups = res.groups || [];
  const policies = res.policies || {};
  const defGrp = policies.default_group || (groups.length ? groups[groups.length - 1].name : 'PROXY');
  const clients = policies.clients || [];

  const groupCards = groups.slice(0, 2).map((g, idx) => {
    const isDefault = g.name === defGrp;
    const themeCls = idx === 0
      ? 'bg-indigo-500/10 border-indigo-500/30 hover:border-indigo-400 text-indigo-300'
      : 'bg-cyan-500/10 border-cyan-500/30 hover:border-cyan-400 text-cyan-300';
    const badgeCls = idx === 0 ? 'bg-indigo-500/20 text-indigo-300' : 'bg-cyan-500/20 text-cyan-300';
    const nodeCnt = Math.max(0, (g.nodes || []).length - 1);
    return `
      <div onclick="quickSwitchVpnGroup('${escapeAttr(g.name)}')" class="p-3.5 rounded-2xl border cursor-pointer transition ${themeCls}">
        <div class="flex items-center justify-between">
          <span class="font-bold">🚀 ${escapeHtml(g.name)} ${isDefault ? '<span class="text-[10px] opacity-80">(默认出口)</span>' : ''}</span>
          <span class="text-[10px] px-2 py-0.5 rounded font-mono ${badgeCls}">${nodeCnt} 节点</span>
        </div>
        <div class="mt-1.5 font-mono text-white font-semibold truncate">当前: ${escapeHtml(g.selected || '--')}</div>
        <div class="mt-1 text-[11px] font-mono text-emerald-400 truncate" id="vpn-grp-exit-${idx}">出口校验: 点击右上角「出口探测」</div>
        <div class="mt-0.5 text-[11px] text-slate-400">${isDefault ? '未单独绑定的局域网终端默认走此策略组' : '可在设备管理中将指定终端 IP 分流至此策略组'}</div>
      </div>
    `;
  });

  const policyCard = `
    <div class="p-3.5 rounded-2xl bg-slate-900/70 border border-slate-800 flex flex-col justify-between">
      <div>
        <div class="font-bold text-white flex items-center justify-between">
          <span>📌 终端 IP 分流规则</span>
          <span class="text-[11px] text-emerald-400 font-mono" id="vpn-bound-summary">共 ${clients.length} 条设备绑定</span>
        </div>
        <p class="text-[11px] text-slate-400 mt-1">支持按 MAC 分配固定 IP 并指定走任意策略组或纯直连 (DIRECT)</p>
      </div>
      <button onclick="jumpToLanPolicyCard()" class="mt-2 w-full py-1.5 bg-slate-800 hover:bg-slate-700 text-cyan-300 rounded-xl text-xs font-medium border border-slate-700 transition">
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

function jumpToLanPolicyCard() {
  switchTab('wifi');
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

function renderNodesForCurrentGroup() {
  if (!currentVpnNodesData || !currentVpnNodesData.groups) return;
  const groupName = document.getElementById('vpn-select-group').value;
  const g = currentVpnNodesData.groups.find(x => x.name === groupName) || currentVpnNodesData.groups[0];
  const tbody = document.getElementById('vpn-nodes-tbody');
  const selectedNode = g.selected;

  tbody.innerHTML = g.nodes.map(n => {
    const isSel = n.name === selectedNode;
    const rowBg = isSel ? 'bg-cyan-500/10' : '';
    const delayTxt = n.delay ? `${n.delay} ms` : (n.tested ? '超时' : '未测');
    const delayColor = n.delay ? (n.delay < 150 ? 'text-emerald-400' : 'text-amber-400') : 'text-slate-500';

    return `
      <tr class="${rowBg} hover:bg-slate-800/40 transition">
        <td class="py-3 pl-2 font-medium ${isSel ? 'text-cyan-300 font-bold' : 'text-white'}">
          ${isSel ? '<span class="inline-block w-2 h-2 rounded-full bg-cyan-400 mr-1.5 animate-pulse"></span>' : ''}
          ${escapeHtml(n.name)}
        </td>
        <td class="py-3">${renderProtoBadge(n)}</td>
        <td class="py-3 font-mono ${delayColor}" id="delay-${safeId(n.name)}">${delayTxt}</td>
        <td class="py-3 pr-2 text-right space-x-1.5 font-sans">
          <button onclick="testSingleNodeDelay('${escapeAttr(g.name)}', '${escapeAttr(n.name)}')" class="px-2.5 py-1 bg-slate-800 hover:bg-slate-700 text-slate-300 hover:text-white rounded-lg text-xs transition">测速</button>
          <button onclick="selectVpnNode('${escapeAttr(g.name)}', '${escapeAttr(n.name)}')" class="px-2.5 py-1 ${isSel ? 'bg-emerald-500/20 text-emerald-400 border border-emerald-500/30' : 'bg-cyan-600 hover:bg-cyan-500 text-black font-semibold'} rounded-lg text-xs transition" ${isSel ? 'disabled' : ''}>
            ${isSel ? '当前选中' : '选择'}
          </button>
        </td>
      </tr>
    `;
  }).join('');
}

function safeId(str) {
  return btoa(unescape(encodeURIComponent(str))).replace(/[^a-zA-Z0-9]/g, '');
}

async function testSingleNodeDelay(groupName, nodeName) {
  const cell = document.getElementById(`delay-${safeId(nodeName)}`);
  if (cell) cell.innerText = '测速中...';
  const res = await apiCall('vpn.node_delay', { id: currentVpnProfileId, group: groupName, node: nodeName });
  if (cell) {
    if (res && res.delay > 0) {
      cell.innerText = `${res.delay} ms`;
      cell.className = 'py-3 font-mono ' + (res.delay < 150 ? 'text-emerald-400' : 'text-amber-400');
    } else {
      cell.innerText = '超时/失败';
      cell.className = 'py-3 font-mono text-rose-400';
    }
  }
}

async function testAllNodesDelay() {
  if (!currentVpnNodesData) return;
  const groupName = document.getElementById('vpn-select-group').value;
  const g = currentVpnNodesData.groups.find(x => x.name === groupName);
  if (!g || !g.nodes.length) return;

  const btn = document.getElementById('btn-test-all-nodes');
  btn.disabled = true;
  btn.innerText = '正在并发测速...';

  const nodes = g.nodes;
  let idx = 0;
  async function worker() {
    while (idx < nodes.length) {
      const n = nodes[idx++];
      await testSingleNodeDelay(groupName, n.name);
    }
  }

  await Promise.all([worker(), worker(), worker()]);
  btn.disabled = false;
  btn.innerText = '一键测速当前组';
  showToast(`【${groupName}】全部节点测速完毕`);
}

async function selectVpnNode(groupName, nodeName) {
  showToast(`正在将【${groupName}】切换至: ${nodeName}...`);
  const res = await apiCall('vpn.node_select', { id: currentVpnProfileId, group: groupName, node: nodeName });
  if (res && res.ok) {
    showToast(`【${groupName}】已无感切换至: ${nodeName}`);
    currentVpnNodesData = res;
    updateDualGroupSummary(res);
    renderNodesForCurrentGroup();
  } else {
    showToast('切换失败: ' + (res.error || '未知错误'), false);
  }
}

async function changeVpnProfile(profId) {
  showToast(`正在切换到配置: ${profId}...`);
  const res = await apiCall('vpn.use', { id: profId });
  if (res && res.ok) {
    showToast('配置切换成功');
    loadFullVpnData();
  } else {
    showToast('切换失败: ' + (res.error || '错误'), false);
  }
}

async function fetchExitIp() {
  const el = document.getElementById('vpn-exit-ip');
  const el0 = document.getElementById('vpn-grp-exit-0');
  const el1 = document.getElementById('vpn-grp-exit-1');
  const btn = document.getElementById('btn-probe-ip');
  if (el) el.innerText = '正在探测出口 IP...';
  if (el0) el0.innerText = '正在探测策略组真实出口 IP 与 ISP...';
  if (el1) el1.innerText = '正在探测策略组真实出口 IP 与 ISP...';
  if (btn) btn.disabled = true;

  try {
    const res = await apiCall('vpn.group_exit_ips');
    if (res && res.ok) {
      const list = res.groups || [res.home, res.direct].filter(Boolean);
      list.forEach((item, idx) => {
        const targetEl = document.getElementById(`vpn-grp-exit-${idx}`);
        if (!targetEl) return;
        if (item && item.ip) {
          const loc = [item.country, item.region].filter(Boolean).join('·');
          const ispTag = item.is_residential ? '🏡非机房/住宅ISP' : (item.hosting === true ? '🏢数据中心' : '🌐ISP');
          targetEl.innerText = `出口: ${item.ip} (${loc || '海外'} · ${item.isp || item.org || 'ISP'} · ${ispTag})`;
        } else {
          targetEl.innerText = '出口: 探测超时 (请切换该组节点后再试)';
        }
      });

      if (el) {
        const summaryParts = list.filter(Boolean).map(x => `${x.group}:${x.ip || '超时'}`);
        el.innerText = summaryParts.length ? summaryParts.join(' | ') : '探测超时';
      }
      showToast('策略组出口 IP 探测完成');
      return;
    }
  } catch (e) {} finally {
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
    showToast('切换断网保护失败: ' + (res.error || ''), false);
  }
  loadFullVpnData();
}

// 订阅管理
async function loadVpnSubs() {
  const box = document.getElementById('vpn-subs-list');
  const autoBox = document.getElementById('vpn-sub-auto-info');
  box.innerHTML = '<div class="text-slate-500 text-center py-6">正在加载订阅源...</div>';
  const [res, autoRes] = await Promise.all([
    apiCall('vpn.subs'),
    apiCall('vpn.sub_auto_status').catch(() => null),
  ]);
  if (autoBox && autoRes && autoRes.ok && autoRes.state) {
    const st = autoRes.state;
    const lastChk = st.last_check_at ? escapeHtml(st.last_check_at) : '尚未检测';
    const lastChg = st.last_change_at ? escapeHtml(st.last_change_at) : '暂无变更记录';
    const nextChk = st.next_check_at ? escapeHtml(st.next_check_at) : '约 24 小时后';
    autoBox.innerHTML = `⏰ 24h 自动检测（仅内容有变更时更新）：上次检测 <span class="text-slate-200 font-mono">${lastChk}</span> · 上次实质变更 <span class="text-emerald-300 font-mono">${lastChg}</span> · 下次巡检 <span class="text-cyan-300 font-mono">${nextChk}</span>`;
  }
  if (res && res.subscriptions && res.subscriptions.length) {
    box.innerHTML = res.subscriptions.map(s => `
      <div class="p-3 bg-slate-900/60 border border-slate-800 rounded-xl flex items-center justify-between">
        <div>
          <div class="flex items-center gap-2">
            <span class="font-bold text-white text-xs">${escapeHtml(s.name || s.id)}</span>
            <span class="px-2 py-0.5 rounded bg-indigo-500/20 text-indigo-300 border border-indigo-500/30 text-[10px] font-mono">策略组: ${escapeHtml(s.group || s.name || s.id)}</span>
          </div>
          <div class="text-[11px] text-slate-400 font-mono mt-0.5 truncate max-w-xs sm:max-w-md">${escapeHtml(s.host || '')} · 包含 ${s.count || 0} 个节点</div>
        </div>
        <div class="flex items-center gap-2">
          <button onclick="refreshSingleSub('${escapeAttr(s.id)}')" class="px-2.5 py-1 bg-cyan-600 hover:bg-cyan-500 text-black font-bold text-xs rounded-lg transition">更新</button>
          <button onclick="deleteSingleSub('${escapeAttr(s.id)}')" class="px-2.5 py-1 bg-slate-800 hover:bg-rose-950 text-rose-400 rounded-lg text-xs transition">删除</button>
        </div>
      </div>
    `).join('');
  } else {
    box.innerHTML = '<div class="text-slate-500 text-center py-6">暂无订阅，请在右侧添加 Clash / Mihomo 订阅链接</div>';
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
      showToast(`检测到订阅变更 (${chg})，已更新并热重载`);
      loadVpnNodes(currentVpnProfileId);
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
      showToast(`订阅 ${id} 已更新并热重载`);
      loadVpnNodes(currentVpnProfileId);
    }
    loadVpnSubs();
  }, '⏳ 更新中...', `vpn.sub_refresh:${id}`);
}

async function deleteSingleSub(id) {
  if (!confirm(`确定删除订阅 ${id} 吗？`)) return;
  return withBusy(null, async () => {
    await apiCall('vpn.sub_remove', { id });
    showToast('订阅已删除');
    loadVpnSubs();
    loadVpnNodes(currentVpnProfileId);
  }, '', `vpn.sub_remove:${id}`);
}

async function addSubscription() {
  const name = document.getElementById('sub-add-name').value.trim();
  const groupEl = document.getElementById('sub-add-group');
  const group = groupEl ? groupEl.value.trim() : '';
  const url = document.getElementById('sub-add-url').value.trim();
  const interval = Number(document.getElementById('sub-add-int').value) || 24;
  if (!name || !url) return showToast('请输入订阅名称和 URL', false);
  return withBusy(null, async () => {
    showToast('正在添加并拉取订阅节点...');
    const res = await apiCall('vpn.sub_add', { name, group: group || name, url, interval }, { timeout: 120000 });
    if (res && res.ok) {
      showToast('订阅添加成功并已自动生成策略组');
      document.getElementById('sub-add-url').value = '';
      loadVpnSubs();
      loadVpnNodes(currentVpnProfileId);
    } else {
      showToast('添加失败: ' + ((res && res.error) || ''), false);
    }
  }, '⏳ 拉取中...', 'vpn.sub_add');
}

// Profiles 管理
async function loadVpnProfiles() {
  const box = document.getElementById('vpn-profiles-list');
  box.innerHTML = '<div class="text-slate-500 text-center py-6">正在读取配置文件...</div>';
  const res = await apiCall('vpn.profiles');
  if (res && res.profiles && res.profiles.length) {
    box.innerHTML = res.profiles.map(p => `
      <div class="p-3 bg-slate-900/60 border border-slate-800 rounded-xl flex items-center justify-between">
        <div>
          <div class="font-bold text-white text-xs">${escapeHtml(p.name || p.id)} ${p.active ? '<span class="px-1.5 py-0.5 rounded bg-emerald-500/20 text-emerald-400 text-[10px] ml-1">当前在用</span>' : ''}</div>
          <div class="text-[11px] text-slate-400 font-mono mt-0.5">类型: ${escapeHtml(p.type)} · 核心: ${escapeHtml(p.engine)}</div>
        </div>
        <div class="flex items-center gap-2">
          ${!p.active ? `<button onclick="changeVpnProfile('${escapeJs(p.id)}')" class="px-2.5 py-1 bg-indigo-600 hover:bg-indigo-500 text-white rounded-lg text-xs">启用</button>` : ''}
          <button onclick="removeVpnProfile('${escapeJs(p.id)}')" class="px-2 py-1 text-rose-400 hover:underline text-xs">删除</button>
        </div>
      </div>
    `).join('');
  } else {
    box.innerHTML = '<div class="text-slate-500 text-center py-6">暂无配置文件</div>';
  }
}

async function addProfileDirect() {
  const d = document.getElementById('profile-add-data').value.trim();
  const name = document.getElementById('profile-add-name').value.trim();
  if (!d) return showToast('请粘贴配置或节点分享链接', false);
  showToast('正在解析并导入配置...');
  const isLink = /^(vless|vmess|trojan|ss|hysteria2|hy2|tuic|wireguard|wg):\/\//.test(d);
  const req = { source: isLink ? 'link' : 'text', data: d };
  if (name) req.name = name;
  const res = await apiCall('vpn.add', req);
  if (res && res.ok) {
    showToast('导入成功');
    document.getElementById('profile-add-data').value = '';
    loadVpnProfiles();
  } else {
    showToast('导入失败: ' + (res.error || ''), false);
  }
}

async function removeVpnProfile(id) {
  if (!confirm(`确定删除配置 ${id} 吗？`)) return;
  await apiCall('vpn.remove', { id });
  showToast('配置已删除');
  loadVpnProfiles();
}

// 核心引擎与 Mihomo 在线升级中心
async function loadVpnEngines() {
  const tbody = document.getElementById('vpn-engines-tbody');
  if (tbody) tbody.innerHTML = '<tr><td colspan="5" class="py-6 text-center text-slate-500 font-sans">正在读取核心引擎状态...</td></tr>';
  checkMihomoUpdate(false);
  const res = await apiCall('vpn.engines');
  if (res && res.engines && tbody) {
    tbody.innerHTML = res.engines.map(e => {
      let actionHtml = '';
      if (!e.installed) {
        actionHtml = `<button onclick="installVpnEngine('${escapeAttr(e.name)}')" class="px-2.5 py-1 bg-cyan-600 hover:bg-cyan-500 text-black font-bold rounded-lg text-xs">一键安装</button>`;
      } else if (e.name === 'mihomo') {
        if (e.has_update && e.latest_version) {
          actionHtml = `<button onclick="startMihomoUpdate('all')" class="px-2.5 py-1 bg-amber-400 hover:bg-amber-300 text-black font-bold rounded-lg text-xs">⬆️ 升至 v${escapeHtml(e.latest_version)}</button>`;
        } else {
          actionHtml = `<button onclick="checkMihomoUpdate(true)" class="px-2.5 py-1 bg-slate-800 hover:bg-slate-700 text-cyan-300 border border-slate-700 rounded-lg text-xs">检测/更新</button>`;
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
    showToast(`正在下载并安装引擎: ${name} (需要网络)...`);
    await apiCall('vpn.engine_install', { name }, { timeout: 120000 });
    showToast('安装任务已下发');
    setTimeout(loadVpnEngines, 4000);
  }, '安装中...', `vpn.engine_install:${name}`);
}

// VPN 日志
async function fetchVpnLogs() {
  const box = document.getElementById('vpn-log-content');
  box.innerText = '正在读取日志...';
  const res = await apiCall('vpn.logs', { lines: 200 });
  if (res && res.log) {
    box.innerText = res.log;
    box.scrollTop = box.scrollHeight;
  } else {
    box.innerText = '暂无运行日志';
  }
}

// =========================================================================
// 短信、OTP 验证码提取、Bark/TG/Webhook 推送、USSD 与信令语音保号
// =========================================================================
function getSelectedSmsSlot() {
  const el = document.getElementById('sms-slot-select');
  if (!el || !el.value) return null;
  const n = parseInt(el.value, 10);
  return (n === 1 || n === 2) ? n : null;
}

function onSmsSlotChange() {
  const sl = getSelectedSmsSlot();
  const hint = document.getElementById('sms-send-slot-hint');
  if (hint) hint.innerText = sl ? `使用: SIM ${sl}` : '使用: 当前主卡';
  fetchSmsList();
  loadCallStatus();
}

async function loadSmsTab() {
  fetchSmsList();
  loadCommPushConfig();
  loadCallStatus();
}

let _smsReqSeq = 0;

async function fetchSmsList() {
  const reqSeq = ++_smsReqSeq;
  const container = document.getElementById('sms-list-container');
  if (container) container.innerHTML = '<div class="text-center py-6 text-xs text-slate-500">正在读取短信...</div>';
  const sl = getSelectedSmsSlot();
  const req = sl ? { slot: sl } : {};
  const res = await apiCall('sms.list', req);
  if (reqSeq !== _smsReqSeq) return;
  const messages = (res && res.messages) || (res && res.data && res.data.messages) || [];
  const badge = document.getElementById('sms-count-badge');
  if (badge) badge.innerText = `${messages.length} 条 · SIM ${res && res.slot ? res.slot : (sl || '主卡')}`;
  if (!container) return;

  if (messages.length) {
    container.innerHTML = messages.map(m => {
      const textBody = m.text || m.body || '';
      const sender = m.sender || m.number || m.from || '未知号码';
      const dateStr = m.time || m.date || m.timestamp || '';
      const msgId = m.id !== undefined ? m.id : m.index;
      const otp = m.otp_code || ((textBody.match(/\b\d{4,8}\b/) || [])[0] || '');
      const codeHtml = otp
        ? `<button type="button" onclick="copyText('${escapeJs(otp)}')" class="px-2 py-0.5 rounded-lg bg-cyan-500/20 text-cyan-200 border border-cyan-500/40 text-[10px] font-mono font-bold hover:bg-cyan-500/35 ml-2 transition">🔑 复制验证码: ${escapeHtml(otp)}</button>`
        : '';
      return `
        <div class="p-3 bg-slate-900/75 border border-slate-800 hover:border-slate-700 rounded-xl space-y-1.5 text-xs transition">
          <div class="flex flex-wrap justify-between items-center gap-1 text-slate-400">
            <span class="font-bold text-white font-mono flex items-center flex-wrap">${escapeHtml(sender)}${codeHtml}</span>
            <span class="text-[11px] font-mono text-slate-400">${escapeHtml(dateStr)}</span>
          </div>
          <div class="text-slate-200 leading-relaxed break-words">${escapeHtml(textBody)}</div>
          <div class="flex justify-end pt-1">
            <button type="button" onclick="deleteSms('${escapeJs(msgId)}')" class="text-[10px] text-rose-400 hover:text-rose-300">删除短信</button>
          </div>
        </div>
      `;
    }).join('');
  } else {
    const errHint = (res && !res.ok && res.error) ? `（提示: ${escapeHtml(res.error)}）` : '';
    container.innerHTML = `<div class="text-center py-8 text-xs text-slate-500">当前所选卡槽收件箱暂无短信 ${errHint}</div>`;
  }
}

function copyText(txt, label = '') {
  if (!txt) return;
  const str = String(txt);
  const disp = str.length > 14 ? `${str.slice(0, 6)}••••••${str.slice(-4)} (完整 ${str.length} 位)` : str;
  const msg = label ? `已复制${label}: ${disp}` : `已复制: ${disp}`;
  if (navigator.clipboard && window.isSecureContext && navigator.clipboard.writeText) {
    navigator.clipboard.writeText(str).then(() => showToast(msg)).catch(() => {
      if (_legacyExecCopy(str)) showToast(msg);
      else window.prompt('请手动复制:', str);
    });
  } else if (_legacyExecCopy(str)) {
    showToast(msg);
  } else {
    window.prompt('请手动复制:', str);
  }
}

async function sendSms() {
  const to = document.getElementById('sms-to').value.trim();
  const content = document.getElementById('sms-content').value.trim();
  if (!to || !content) return showToast('请输入收件人号码和短信内容', false);
  return withBusy(null, async () => {
    const sl = getSelectedSmsSlot();
    showToast(`正在通过 ${sl ? ('SIM ' + sl) : '当前主卡'} 发送短信...`);
    const req = { number: to, text: content };
    if (sl) req.slot = sl;
    const res = await apiCall('sms.send', req);
    if (res && res.ok) {
      showToast('短信已发送成功');
      document.getElementById('sms-content').value = '';
    } else {
      showToast('发送失败: ' + ((res && res.error) || '请确认该卡已驻网或处于活动态'), false);
    }
  }, '⏳ 发送中...', 'sms.send');
}

async function deleteSms(id) {
  if (!confirm('确定删除此短信？')) return;
  const sl = getSelectedSmsSlot();
  const req = { id: String(id) };
  if (sl) req.slot = sl;
  await apiCall('sms.delete', req);
  showToast('短信已删除');
  fetchSmsList();
}

async function deleteAllSms() {
  const sl = getSelectedSmsSlot();
  if (!confirm(`确定清空 ${sl ? ('SIM ' + sl) : '当前主卡'} 收件箱中的全部短信吗？`)) return;
  const req = { id: 'all' };
  if (sl) req.slot = sl;
  const res = await apiCall('sms.delete', req);
  if (res && res.ok) {
    showToast('已清空该卡槽短信');
    fetchSmsList();
  } else {
    showToast('清空失败: ' + ((res && res.error) || ''), false);
  }
}

let commPushConfigCache = {};

function openEsimForwarding() {
  switchTab('esim');
  if (typeof switchEsimSubtab === 'function') switchEsimSubtab('forward');
}

function syncSmsPushSummary(res) {
  const cfg = (res && res.config) || {};
  const bt = (res && res.tg_bot) || {};
  const evs = (res && res.events) || [];
  const activeNames = [];
  if (cfg.tg_configured) activeNames.push('Telegram');
  if (cfg.bark_configured) activeNames.push('Bark');
  if (cfg.pushplus_configured) activeNames.push('PushPlus');
  if (cfg.webhook_configured) activeNames.push('Webhook');
  if (cfg.smtp_configured) activeNames.push('邮件');

  const badge = document.getElementById('sms-push-summary-badge');
  if (badge) {
    if (cfg.enabled && activeNames.length) {
      badge.innerText = '已启用转发';
      badge.className = 'px-2 py-0.5 rounded-full text-[10px] font-mono bg-emerald-500/20 text-emerald-300 border border-emerald-500/40 font-bold';
    } else if (activeNames.length) {
      badge.innerText = '已配通道 (总开关关)';
      badge.className = 'px-2 py-0.5 rounded-full text-[10px] font-mono bg-amber-500/15 text-amber-300 border border-amber-500/35';
    } else {
      badge.innerText = '未配置';
      badge.className = 'px-2 py-0.5 rounded-full text-[10px] font-mono bg-slate-800 text-slate-400 border border-slate-700';
    }
  }

  const chSum = document.getElementById('sms-push-channels-summary');
  if (chSum) {
    chSum.innerText = activeNames.length ? activeNames.join(' · ') : '尚未配置推送通道';
    chSum.className = activeNames.length ? 'font-mono text-emerald-300' : 'font-mono text-slate-500';
  }

  const botSum = document.getElementById('sms-push-bot-summary');
  if (botSum) {
    if (bt.running) {
      botSum.innerText = `运行中 (已处理 ${bt.handled_count || 0} 次)`;
      botSum.className = 'font-mono text-emerald-400';
    } else if (bt.enabled && !bt.configured) {
      botSum.innerText = '等待填写 Token/Chat ID';
      botSum.className = 'font-mono text-amber-300';
    } else if (bt.last_error) {
      botSum.innerText = `异常: ${bt.last_error}`;
      botSum.className = 'font-mono text-rose-400';
    } else {
      botSum.innerText = '未启用 (0 线程)';
      botSum.className = 'font-mono text-slate-500';
    }
  }

  const miniBox = document.getElementById('sms-push-events-mini');
  if (miniBox) {
    if (!evs.length) {
      miniBox.innerHTML = '<div class="text-slate-500">暂无推送或来电事件</div>';
    } else {
      miniBox.innerHTML = evs.slice(0, 3).map(e => `
        <div class="p-1.5 rounded-lg bg-slate-900/70 border border-slate-800/80 flex justify-between gap-2">
          <span class="${e.ok ? 'text-emerald-300' : 'text-rose-400'} truncate">${escapeHtml(e.title || '')}</span>
          <span class="text-slate-500 text-[10px] shrink-0">${escapeHtml((e.time || '').slice(5, 16))}</span>
        </div>
      `).join('');
    }
  }

  // 同步 eSIM 工作台顶部胶囊与子标签徽标
  const tabFwd = document.getElementById('esim-tab-fwd-badge');
  if (tabFwd) {
    if (cfg.enabled && activeNames.length) {
      tabFwd.innerText = '已开启';
      tabFwd.className = 'px-1.5 py-0.5 rounded-full text-[10px] font-mono bg-emerald-500/20 text-emerald-300 border border-emerald-500/40';
    } else if (activeNames.length) {
      tabFwd.innerText = '待开启';
      tabFwd.className = 'px-1.5 py-0.5 rounded-full text-[10px] font-mono bg-amber-500/15 text-amber-300 border border-amber-500/35';
    } else {
      tabFwd.innerText = '未配置';
      tabFwd.className = 'px-1.5 py-0.5 rounded-full text-[10px] font-mono bg-slate-800 text-slate-400 border border-slate-700';
    }
  }

  const heroTg = document.getElementById('esim-hero-tg-pill');
  if (heroTg) {
    if (cfg.tg_configured && cfg.enabled) {
      heroTg.innerText = bt.running ? '🤖 TG 转发 + Bot 运行中' : '🤖 TG 转发已开启';
      heroTg.className = 'px-2 py-0.5 rounded-lg bg-emerald-500/15 hover:border-emerald-400/50 text-emerald-300 border border-emerald-500/35 font-mono transition';
    } else if (cfg.enabled && activeNames.length) {
      heroTg.innerText = `🤖 转发: ${activeNames.join('+')}`;
      heroTg.className = 'px-2 py-0.5 rounded-lg bg-cyan-500/15 hover:border-cyan-400/50 text-cyan-300 border border-cyan-500/35 font-mono transition';
    } else if (activeNames.length) {
      heroTg.innerText = `🤖 ${activeNames.join('+')} (总开关关)`;
      heroTg.className = 'px-2 py-0.5 rounded-lg bg-amber-500/15 hover:border-amber-400/50 text-amber-300 border border-amber-500/35 font-mono transition';
    } else {
      heroTg.innerText = '🤖 TG/转发: 未配置';
      heroTg.className = 'px-2 py-0.5 rounded-lg bg-slate-900/90 hover:border-sky-500/40 text-slate-400 border border-slate-800 font-mono transition';
    }
  }

  const inboxPill = document.getElementById('vowifi-inbox-fwd-pill');
  if (inboxPill) {
    if (cfg.tg_configured && cfg.enabled) {
      inboxPill.innerText = '🤖 TG 自动转发: 已开启 →';
      inboxPill.className = 'px-2 py-0.5 rounded-full text-[10px] font-mono bg-emerald-500/15 hover:border-emerald-400/50 text-emerald-300 border border-emerald-500/35 transition';
    } else if (cfg.enabled && activeNames.length) {
      inboxPill.innerText = `🤖 转发已开 (${activeNames.join('+')}) →`;
      inboxPill.className = 'px-2 py-0.5 rounded-full text-[10px] font-mono bg-cyan-500/15 hover:border-cyan-400/50 text-cyan-300 border border-cyan-500/35 transition';
    } else if (activeNames.length) {
      inboxPill.innerText = '🤖 已配置转发 (总开关未开) →';
      inboxPill.className = 'px-2 py-0.5 rounded-full text-[10px] font-mono bg-amber-500/15 hover:border-amber-400/50 text-amber-300 border border-amber-500/35 transition';
    } else {
      inboxPill.innerText = '🤖 配置 TG / 短信转发 →';
      inboxPill.className = 'px-2 py-0.5 rounded-full text-[10px] font-mono bg-slate-900 hover:border-sky-500/40 text-slate-400 border border-slate-700 transition';
    }
  }
}

async function loadCommPushConfig() {
  const res = await apiCall('comm.push_get');
  if (!res || !res.ok) return;
  const cfg = res.config || {};
  commPushConfigCache = cfg;
  if (document.getElementById('comm-push-enabled')) document.getElementById('comm-push-enabled').checked = !!cfg.enabled;
  if (document.getElementById('comm-push-sms')) document.getElementById('comm-push-sms').checked = cfg.push_sms !== false;
  if (document.getElementById('comm-push-calls')) document.getElementById('comm-push-calls').checked = cfg.push_calls !== false;
  if (document.getElementById('comm-auto-hangup')) document.getElementById('comm-auto-hangup').checked = !!cfg.auto_hangup_calls;
  if (document.getElementById('comm-tg-bot-enabled')) document.getElementById('comm-tg-bot-enabled').checked = !!cfg.tg_bot_enabled;

  const barkSt = document.getElementById('comm-bark-status');
  if (barkSt) {
    barkSt.innerText = cfg.bark_configured ? `已配置 (${cfg.bark_preview})` : '未配置';
    barkSt.className = cfg.bark_configured ? 'text-emerald-400 font-mono text-[11px]' : 'text-slate-500 font-mono text-[11px]';
  }
  const barkIn = document.getElementById('comm-bark-url');
  if (barkIn) {
    barkIn.placeholder = cfg.bark_preview ? `已保存: ${cfg.bark_preview} (留空保持不变)` : 'https://api.day.app/您的BarkKey';
  }

  const tgSt = document.getElementById('comm-tg-status');
  if (tgSt) {
    if (cfg.tg_configured) {
      tgSt.innerText = `已配置 (${cfg.tg_token_preview})`;
      tgSt.className = 'px-2 py-0.5 rounded-full text-[10px] font-mono bg-emerald-500/15 text-emerald-300 border border-emerald-500/35';
    } else if (cfg.tg_token_set) {
      tgSt.innerText = '已填 Token · 缺 Chat ID';
      tgSt.className = 'px-2 py-0.5 rounded-full text-[10px] font-mono bg-amber-500/15 text-amber-300 border border-amber-500/35';
    } else {
      tgSt.innerText = '未配置';
      tgSt.className = 'px-2 py-0.5 rounded-full text-[10px] font-mono bg-slate-800 text-slate-400 border border-slate-700';
    }
  }
  const tgTokIn = document.getElementById('comm-tg-token');
  if (tgTokIn) {
    tgTokIn.placeholder = cfg.tg_token_set ? `已保存 (${cfg.tg_token_preview || '已设置'}) (留空保持不变)` : '123456:ABC-DEF...';
  }
  const tgChatIn = document.getElementById('comm-tg-chat');
  if (tgChatIn && document.activeElement !== tgChatIn) tgChatIn.value = cfg.tg_chat_id || '';
  const tgApiBaseIn = document.getElementById('comm-tg-api-base');
  if (tgApiBaseIn && document.activeElement !== tgApiBaseIn) tgApiBaseIn.value = cfg.tg_api_base || '';

  const whSt = document.getElementById('comm-wh-status');
  if (whSt) {
    whSt.innerText = cfg.webhook_configured ? `已配置 (${cfg.webhook_preview})` : '未配置';
    whSt.className = cfg.webhook_configured ? 'text-emerald-400 font-mono text-[11px]' : 'text-slate-500 font-mono text-[11px]';
  }
  const whIn = document.getElementById('comm-wh-url');
  if (whIn) {
    whIn.placeholder = cfg.webhook_preview ? `已保存: ${cfg.webhook_preview} (留空保持不变)` : 'https://example.com/webhook';
  }
  const whSecIn = document.getElementById('comm-wh-secret');
  if (whSecIn) {
    whSecIn.placeholder = cfg.webhook_secret_set ? '已设置签名密钥' : 'Secret (可选)';
  }

  const ppSt = document.getElementById('comm-pushplus-status');
  if (ppSt) {
    ppSt.innerText = cfg.pushplus_configured ? `已配置 (${cfg.pushplus_preview})` : '未配置';
    ppSt.className = cfg.pushplus_configured ? 'text-emerald-400 font-mono text-[11px]' : 'text-slate-500 font-mono text-[11px]';
  }
  const ppIn = document.getElementById('comm-pushplus-token');
  if (ppIn) {
    ppIn.placeholder = cfg.pushplus_configured ? `已保存 (${cfg.pushplus_preview})` : '输入 PushPlus Token';
  }

  const smtpSt = document.getElementById('comm-smtp-status');
  if (smtpSt) {
    smtpSt.innerText = cfg.smtp_configured ? `已配置 (${cfg.smtp_host})` : '未配置';
    smtpSt.className = cfg.smtp_configured ? 'text-emerald-400 font-mono text-[11px]' : 'text-slate-500 font-mono text-[11px]';
  }
  const setIfIdle = (id, v) => {
    const el = document.getElementById(id);
    if (el && document.activeElement !== el) el.value = v;
  };
  setIfIdle('comm-smtp-host', cfg.smtp_host || '');
  setIfIdle('comm-smtp-port', cfg.smtp_port || 465);
  setIfIdle('comm-smtp-tls', cfg.smtp_tls || 'ssl');
  setIfIdle('comm-smtp-user', cfg.smtp_user || '');
  setIfIdle('comm-smtp-from', cfg.smtp_from || '');
  setIfIdle('comm-smtp-to', cfg.smtp_to || '');
  const smtpPassEl = document.getElementById('comm-smtp-pass');
  if (smtpPassEl) smtpPassEl.placeholder = cfg.smtp_pass_set ? '已保存密码 (留空保持不变)' : 'SMTP 授权码/密码';

  const kwEl = document.getElementById('comm-keyword-blocklist');
  if (kwEl && document.activeElement !== kwEl) kwEl.value = cfg.keyword_blocklist || '';

  const botSt = document.getElementById('comm-tg-bot-status');
  if (botSt) {
    const bt = res.tg_bot || {};
    if (bt.running) {
      botSt.innerText = `运行中 (已处理 ${bt.handled_count || 0} 次)`;
      botSt.className = 'text-[11px] font-mono text-emerald-400';
    } else if (bt.enabled && !bt.configured) {
      botSt.innerText = '等待填写 Token/Chat ID';
      botSt.className = 'text-[11px] font-mono text-amber-300';
    } else if (bt.last_error) {
      botSt.innerText = `异常: ${bt.last_error}`;
      botSt.className = 'text-[11px] font-mono text-rose-400';
    } else {
      botSt.innerText = '未启用 (0 线程)';
      botSt.className = 'text-[11px] font-mono text-slate-500';
    }
  }

  const rqEl = document.getElementById('comm-retry-stats');
  if (rqEl) {
    const rq = res.retry_queue || {};
    rqEl.innerText = `重试队列：待重试 ${rq.pending || 0} 条${rq.last_error ? ` · 最近失败: ${rq.last_error}` : ''}`;
  }

  const evBox = document.getElementById('comm-events-box');
  if (evBox) {
    const evs = res.events || [];
    if (!evs.length) {
      evBox.innerHTML = '<div class="text-slate-500">暂无推送或来电事件</div>';
    } else {
      evBox.innerHTML = evs.slice(0, 15).map(e => `
        <div class="p-2 rounded-lg bg-slate-900/70 border border-slate-800/80 flex flex-col gap-0.5">
          <div class="flex justify-between gap-2">
            <span class="${e.ok ? 'text-emerald-300' : 'text-rose-400'} font-semibold">${escapeHtml(e.title || '')}</span>
            <span class="text-slate-500 text-[10px] shrink-0">${escapeHtml((e.time || '').slice(5))}</span>
          </div>
          <div class="text-slate-400 text-[10px] break-all">${escapeHtml(e.detail || '')}</div>
        </div>
      `).join('');
    }
  }

  syncSmsPushSummary(res);
}

async function saveCommPushConfig() {
  const getVal = (id) => ((document.getElementById(id) && document.getElementById(id).value) || '').trim();
  const req = {
    enabled: !!document.getElementById('comm-push-enabled')?.checked,
    push_sms: document.getElementById('comm-push-sms') ? !!document.getElementById('comm-push-sms').checked : true,
    push_calls: document.getElementById('comm-push-calls') ? !!document.getElementById('comm-push-calls').checked : true,
    auto_hangup_calls: !!document.getElementById('comm-auto-hangup')?.checked,
    tg_bot_enabled: !!document.getElementById('comm-tg-bot-enabled')?.checked,
    tg_chat_id: getVal('comm-tg-chat'),
    tg_api_base: getVal('comm-tg-api-base'),
    smtp_host: getVal('comm-smtp-host'),
    smtp_port: parseInt(getVal('comm-smtp-port') || '465', 10) || 465,
    smtp_tls: getVal('comm-smtp-tls') || 'ssl',
    smtp_user: getVal('comm-smtp-user'),
    smtp_from: getVal('comm-smtp-from'),
    smtp_to: getVal('comm-smtp-to'),
    keyword_blocklist: getVal('comm-keyword-blocklist'),
  };
  const barkVal = getVal('comm-bark-url');
  if (barkVal) req.bark_url = barkVal;
  const tgTok = getVal('comm-tg-token');
  if (tgTok) req.tg_bot_token = tgTok;
  const whUrl = getVal('comm-wh-url');
  if (whUrl) req.webhook_url = whUrl;
  const whSec = getVal('comm-wh-secret');
  if (whSec) req.webhook_secret = whSec;
  const ppTok = getVal('comm-pushplus-token');
  if (ppTok) req.pushplus_token = ppTok;
  const smtpPass = (document.getElementById('comm-smtp-pass') && document.getElementById('comm-smtp-pass').value) || '';
  if (smtpPass) req.smtp_pass = smtpPass;

  showToast('正在保存多通道转发与防打扰规则...');
  const res = await apiCall('comm.push_set', req);
  if (res && res.ok) {
    ['comm-bark-url', 'comm-tg-token', 'comm-wh-url', 'comm-wh-secret', 'comm-pushplus-token', 'comm-smtp-pass'].forEach(id => {
      const el = document.getElementById(id);
      if (el) el.value = '';
    });

    // 若从转发中心调整了 VoWiFi 短信/来电入队开关，安全同步至 vowifi 配置（不重启隧道）
    const fwdVoSms = document.getElementById('fwd-vowifi-push-sms');
    const fwdVoCalls = document.getElementById('fwd-vowifi-push-calls');
    if (fwdVoSms && fwdVoCalls) {
      const wantSms = !!fwdVoSms.checked;
      const wantCalls = !!fwdVoCalls.checked;
      const peerSms = document.getElementById('vowifi-push-sms');
      const peerCalls = document.getElementById('vowifi-push-calls');
      if (peerSms) peerSms.checked = wantSms;
      if (peerCalls) peerCalls.checked = wantCalls;
      const prevSms = vowifiLastConfigObj.push_sms !== false;
      const prevCalls = vowifiLastConfigObj.push_calls !== false;
      if (wantSms !== prevSms || wantCalls !== prevCalls) {
        const vRes = await apiCall('vowifi.config_set', { push_sms: wantSms, push_calls: wantCalls });
        if (vRes && vRes.ok) renderVowifiStatus(vRes, false, true);
      }
    }

    showToast(res.msg || '推送与来电规则已保存');
    loadCommPushConfig();
  } else {
    showToast('保存失败: ' + ((res && res.error) || ''), false);
  }
}

async function testCommPush(channel = '') {
  const ch = String(channel || '').trim().toLowerCase();
  const label = ch === 'telegram' ? 'Telegram' : (ch || '已配置通道');
  showToast(`正在向 ${label} 发送验证码测试卡片...`);
  const payload = ch ? { channel: ch } : {};
  const res = await apiCall('comm.push_test', payload);
  const tgBox = document.getElementById('comm-tg-test-result');
  if (res && res.ok) {
    const msg = '测试推送已送达: ' + (res.summary || '成功');
    showToast(msg);
    if (ch === 'telegram' && tgBox) {
      tgBox.className = 'p-2.5 rounded-xl border border-emerald-500/40 bg-emerald-950/35 text-emerald-300 text-[11px] font-mono';
      tgBox.innerText = `✅ ${msg}`;
      tgBox.classList.remove('hidden');
    }
    loadCommPushConfig();
  } else {
    const errMsg = '测试推送失败: ' + ((res && (res.error || res.summary)) || '');
    showToast(errMsg, false);
    if (ch === 'telegram' && tgBox) {
      tgBox.className = 'p-2.5 rounded-xl border border-rose-500/40 bg-rose-950/35 text-rose-300 text-[11px] font-mono';
      tgBox.innerText = `❌ ${errMsg}`;
      tgBox.classList.remove('hidden');
    }
  }
}

async function testTelegramBot() {
  const tok = (document.getElementById('comm-tg-token')?.value || '').trim();
  const apiBase = (document.getElementById('comm-tg-api-base')?.value || '').trim();
  const btn = document.getElementById('btn-comm-tg-check');
  const box = document.getElementById('comm-tg-test-result');
  if (btn) { btn.disabled = true; btn.innerText = '⏳ 检测中...'; }
  try {
    const res = await apiCall('comm.tg_test', { tg_bot_token: tok, tg_api_base: apiBase });
    if (res && res.ok) {
      showToast(res.msg || 'Telegram Bot 连通正常');
      if (box) {
        box.className = 'p-2.5 rounded-xl border border-emerald-500/40 bg-emerald-950/35 text-emerald-300 text-[11px] font-mono';
        box.innerText = `✅ ${res.msg} (API: ${res.api_base || 'official'})`;
        box.classList.remove('hidden');
      }
    } else {
      const err = (res && res.error) || 'Bot 检测失败';
      showToast(err, false);
      if (box) {
        box.className = 'p-2.5 rounded-xl border border-rose-500/40 bg-rose-950/35 text-rose-300 text-[11px] font-mono';
        box.innerText = `❌ ${err}`;
        box.classList.remove('hidden');
      }
    }
  } finally {
    if (btn) { btn.disabled = false; btn.innerText = '🔍 检测 Bot (getMe)'; }
  }
}

async function clearPushChannel(ch) {
  const names = { tg: 'Telegram 转发与 Bot', bark: 'Bark', pushplus: 'PushPlus', webhook: 'Webhook', smtp: 'SMTP 邮件' };
  if (!confirm(`确定清空「${names[ch] || ch}」的已保存配置吗？`)) return;
  const req = {};
  req[`clear_${ch}`] = true;
  const res = await apiCall('comm.push_set', req);
  if (res && res.ok) {
    if (ch === 'tg') {
      ['comm-tg-token', 'comm-tg-chat', 'comm-tg-api-base'].forEach(id => {
        const el = document.getElementById(id);
        if (el) el.value = '';
      });
      const tgBox = document.getElementById('comm-tg-test-result');
      if (tgBox) tgBox.classList.add('hidden');
    }
    showToast(`已清空 ${names[ch] || ch} 配置`);
    loadCommPushConfig();
  } else {
    showToast('清空失败: ' + ((res && res.error) || ''), false);
  }
}

async function retryCommPushNow() {
  showToast('正在手动触发重试队列发送...');
  const res = await apiCall('comm.push_retry_now', {});
  if (res && res.ok) {
    showToast(res.msg || '重试任务已完成');
    loadCommPushConfig();
  } else {
    showToast((res && res.error) || '重试失败', false);
  }
}

function quickUssd(code) {
  const el = document.getElementById('ussd-code-input');
  if (el) el.value = code;
  sendUssdCode();
}

async function sendUssdCode() {
  const el = document.getElementById('ussd-code-input');
  const code = el ? el.value.trim() : '';
  if (!code) return showToast('请输入 USSD 指令（如 *101#）', false);
  return withBusy(null, async () => {
    const outBox = document.getElementById('ussd-output-box');
    const sl = getSelectedSmsSlot();
    if (outBox) outBox.innerText = `> 正在向 ${sl ? ('SIM ' + sl) : '当前主卡'} 发送 ${code} (等待基站响应，最长 45s)...`;
    const req = { code };
    if (sl) req.slot = sl;
    const res = await apiCall('ussd.send', req, { timeout: 65000 });
    if (res && res.ok) {
      if (outBox) outBox.innerText = res.text || '(运营商已受理，无文本返回)';
      showToast('USSD 响应已返回');
    } else {
      if (outBox) outBox.innerText = `ERROR: ${(res && res.error) || 'USSD 请求超时或该卡未驻网'}`;
      showToast('USSD 发送失败: ' + ((res && res.error) || ''), false);
    }
  }, '发送中...', 'ussd.send');
}

async function cancelUssdSession() {
  const sl = getSelectedSmsSlot();
  const req = sl ? { slot: sl } : {};
  await apiCall('ussd.cancel', req);
  const outBox = document.getElementById('ussd-output-box');
  if (outBox) outBox.innerText = '// USSD 交互会话已关闭';
  showToast('已结束 USSD 会话');
}

async function loadCallStatus() {
  const sl = getSelectedSmsSlot();
  const res = await apiCall('call.status', sl ? { slot: sl } : {});
  const box = document.getElementById('call-status-box');
  if (!box || !res || !res.ok) return;
  const calls = res.calls || [];
  const recents = res.recent_calls || [];
  let html = '';
  if (calls.length) {
    html += calls.map(c => `<div class="text-emerald-300 font-bold">🟢 [SIM ${res.slot}] ${escapeHtml(c.state_text)}: ${escapeHtml(c.number)}</div>`).join('');
  } else {
    html += `<div class="text-slate-400">SIM ${res.slot} 当前空闲（无活动语音呼叫）</div>`;
  }
  if (recents.length) {
    html += recents.slice(0, 4).map(r => `<div class="text-slate-500 text-[10px]">${escapeHtml((r.time || '').slice(5))} · ${escapeHtml(r.title || '')} (${escapeHtml(r.detail || '')})</div>`).join('');
  }
  box.innerHTML = html;
}

async function dialVoiceCall() {
  const num = (document.getElementById('call-dial-number').value || '').trim();
  if (!num) return showToast('请输入要呼叫的号码（如 10086）', false);
  return withBusy(null, async () => {
    const sl = getSelectedSmsSlot();
    showToast(`正在发起信令语音呼叫: ${num}...`);
    const req = { number: num };
    if (sl) req.slot = sl;
    const res = await apiCall('call.dial', req);
    if (res && res.ok) {
      showToast(res.msg || '呼叫已发起，可响铃数秒后点挂断完成保号');
      setTimeout(loadCallStatus, 1200);
    } else {
      showToast('呼叫失败: ' + ((res && res.error) || ''), false);
    }
  }, '呼叫中...', 'call.dial');
}

async function sendCallDtmf() {
  const digits = (document.getElementById('call-dtmf-digits').value || '').trim();
  if (!digits) return;
  const sl = getSelectedSmsSlot();
  const req = { digits };
  if (sl) req.slot = sl;
  const res = await apiCall('call.dtmf', req);
  if (res && res.ok) {
    showToast(`已发送按键: ${res.digits}`);
    document.getElementById('call-dtmf-digits').value = '';
  } else {
    showToast('DTMF 发送失败: ' + ((res && res.error) || ''), false);
  }
}

async function hangupVoiceCall() {
  const sl = getSelectedSmsSlot();
  const res = await apiCall('call.hangup', sl ? { slot: sl } : {});
  showToast((res && res.msg) || '已发送挂断指令');
  setTimeout(loadCallStatus, 800);
}

// =========================================================================
// AT 终端 (支持切换 SIM 1 / SIM 2 独立 Broker 通道)
// =========================================================================
let atHistoryLoaded = false;
async function loadAtHistory() {
  if (atHistoryLoaded) return;
  atHistoryLoaded = true;
  const res = await apiCall('at.history');
  if (res && res.history && res.history.length) {
    const box = document.getElementById('at-console-out');
    res.history.slice(-10).forEach(h => {
      const item = document.createElement('div');
      item.className = 'text-slate-500 text-[11px] font-mono';
      item.innerText = `[历史 ${h.time || ''}] ${h.command}`;
      box.appendChild(item);
    });
    box.scrollTop = box.scrollHeight;
  }
}

function appendAtLog(cmd, out, slotTag = '') {
  const box = document.getElementById('at-console-out');
  if (!box) return;
  const item = document.createElement('div');
  item.className = 'border-b border-slate-900 pb-1 mb-1';
  item.innerHTML = `<span class="text-cyan-400">&gt; ${slotTag ? '[' + escapeHtml(slotTag) + '] ' : ''}${escapeHtml(cmd)}</span><br><span class="text-emerald-300 whitespace-pre-wrap">${escapeHtml(out)}</span>`;
  box.appendChild(item);
  while (box.children.length > 200) {
    box.removeChild(box.firstChild);
  }
  box.scrollTop = box.scrollHeight;
}

async function execAtCmd(cmd) {
  const slotEl = document.getElementById('at-slot-select');
  const sl = slotEl && slotEl.value ? parseInt(slotEl.value, 10) : null;
  const req = { command: cmd, timeout: 6 };
  if (sl === 1 || sl === 2) req.slot = sl;
  const res = await apiCall('at.send', req);
  const outText = res.text || res.response || (res.ok ? 'OK' : ('ERROR: ' + res.error));
  appendAtLog(cmd, outText, sl ? `SIM ${sl}` : '主卡');
}

function submitAtCmd() {
  const input = document.getElementById('at-cmd-input');
  const cmd = input.value.trim();
  if (!cmd) return;
  execAtCmd(cmd);
  input.value = '';
}

function clearAtTerminal() {
  document.getElementById('at-console-out').innerHTML = '<div class="text-slate-500">// 终端屏幕已清空</div>';
}

async function quickAction(type) {
  if (type === 'reboot') {
    if (!confirm('确定让 U30 Air 软重启吗？设备断网约 1~2 分钟。')) return;
    return withBusy(null, async () => {
      showToast('正在向设备下发 reboot 重启指令...');
      await apiCall('system.reboot');
    }, '重启中...', 'system.reboot');
  } else if (type === 'reconnect-data') {
    await fastRedialCellular();
  } else if (type === 'restart-modem') {
    return withBusy(null, async () => {
      showToast('正在重启调制解调器射频...');
      await apiCall('modem.restart');
    }, '重启基带...', 'modem.restart');
  }
}

// =========================================================================
// 双卡双槽热切、改装无损触点检测、5 步健康诊断与分卡槽 APN 控制中心
// =========================================================================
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

async function loadSimOverview(refreshActive = false) {
  const res = await apiCall('sim.overview', { refresh: !!refreshActive });
  if (!res || !res.ok) return;
  simOverviewCache = res;

  const hotBadge = document.getElementById('sim-hot-badge');
  const btnHot = document.getElementById('btn-enable-sim-hot');
  const allBrokersUp = Array.isArray(res.slots) && res.slots.every(s => s.broker_up);
  if (hotBadge) {
    if (res.available && allBrokersUp) {
      hotBadge.innerText = `⚡ 双卡在线秒切已就绪 · 当前 SIM ${res.active_slot}`;
      hotBadge.className = 'px-2.5 py-0.5 rounded-full text-[11px] font-mono bg-emerald-500/15 text-emerald-300 border border-emerald-500/30';
      if (btnHot) btnHot.classList.add('hidden');
    } else {
      hotBadge.innerText = '⚠️ 副卡 Broker 未激活 (点击右侧一键激活)';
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

  if (!apnSlotInitialized && document.getElementById('apn-target-slot')) {
    apnSlotInitialized = true;
    document.getElementById('apn-target-slot').value = String(res.active_slot || 1);
    loadSlotApnForm(res.active_slot || 1);
  }

  renderSimSwitchBanner(res.switch, res.flash);
  renderSimSlotCards(res);
  if ((res.switch && res.switch.running) || (res.flash && res.flash.running)) {
    startSimSwitchPolling();
  }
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
    if (titleEl) titleEl.innerText = `⏱️ 闪切接码运行中 (${fl.phase === 'listening' ? '正在副卡驻网监听短信' : '正在自动切回主卡'})`;
    if (descEl) descEl.innerText = fl.msg || '';
    if (cdEl) { cdEl.classList.remove('hidden'); cdEl.innerText = `${fl.remaining_s || 0}s`; }
    if (cancelBtn) cancelBtn.classList.remove('hidden');
  } else if (sw && sw.running) {
    banner.classList.remove('hidden');
    banner.className = 'p-3.5 rounded-xl bg-cyan-950/50 border border-cyan-500/40 flex flex-col sm:flex-row sm:items-center justify-between gap-3 text-xs';
    if (spinEl) spinEl.className = 'w-2.5 h-2.5 rounded-full bg-cyan-400 animate-ping shrink-0';
    if (titleEl) titleEl.innerText = `⚡ 正在热切换蜂窝主卡: SIM ${sw.from_slot} → SIM ${sw.target_slot} (已用时 ${sw.elapsed_s || 0}s)`;
    if (descEl) descEl.innerText = sw.msg || '目标卡若超时无法建立数据连接将自动安全回滚至原卡...';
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
    const prof = s.profile || {};
    const tr = s.traffic || {};
    const cardBorder = isAct
      ? 'border-emerald-500/50 bg-gradient-to-br from-slate-900/95 to-emerald-950/20 shadow-lg shadow-emerald-950/20'
      : 'border-slate-800 bg-slate-900/75 hover:border-slate-700';

    const statusBadge = isAct
      ? '<span class="px-2 py-0.5 rounded-full text-[10px] font-bold bg-emerald-500 text-black">🟢 当前上网主卡</span>'
      : '<span class="px-2 py-0.5 rounded-full text-[10px] font-medium bg-slate-800 text-slate-300 border border-slate-700">⚪ 待机副卡</span>';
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
      ? '<span class="text-[10px] text-amber-300 font-mono">⚡超额自动切副卡</span>'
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

          <div class="flex items-start justify-between gap-2">
            <div>
              <div class="text-sm font-bold text-white">${escapeHtml(titleName)}</div>
              <div class="text-[11px] text-slate-400 mt-0.5 flex flex-wrap items-center gap-x-2 gap-y-0.5">
                <span class="text-cyan-300 font-medium">${escapeHtml(carrierStr)}</span>
                <span class="font-mono text-slate-500">接口: ${escapeHtml(s.iface)}</span>
                ${prof.phone ? `<button onclick="copyText('${escapeJs(prof.phone)}')" class="px-1.5 py-0.5 rounded bg-emerald-500/15 hover:bg-emerald-500/25 text-emerald-300 border border-emerald-500/35 font-mono transition" title="点击复制号码">📞 ${escapeHtml(prof.phone)} 📋</button>` : ''}
              </div>
              ${prof.notes ? `<div class="text-[11px] text-slate-400 mt-1">📝 ${escapeHtml(prof.notes)}</div>` : ''}
            </div>
            <button onclick="openSimProfileModal(${s.slot})" class="px-2.5 py-1 rounded-lg bg-slate-800 hover:bg-slate-700 text-cyan-300 border border-slate-700 text-[11px] shrink-0 transition">
              ✏️ 档案/限额
            </button>
          </div>

          <div class="p-2.5 rounded-xl bg-slate-950/80 border border-slate-800/80 space-y-2">
            <div class="flex items-center justify-between text-[11px]">
              <span class="text-slate-400">卡片 ICCID</span>
              ${s.iccid
                ? `<button onclick="copyText('${escapeJs(s.iccid)}')" class="font-mono text-slate-200 hover:text-cyan-300 underline decoration-dotted" title="点击复制完整 20 位 ICCID">${escapeHtml(s.iccid_masked)} 📋</button>`
                : '<span class="font-mono text-slate-500">未读取 (点击下方检测卡槽触点)</span>'}
            </div>
            <div class="space-y-1">
              <div class="flex items-center justify-between text-[11px]">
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
            <button onclick="toggleSlotRadio(${s.slot}, ${!s.radio_enabled})" class="px-2.5 py-1 rounded-lg border font-mono transition ${s.radio_enabled ? 'bg-emerald-500/15 border-emerald-500/35 text-emerald-300' : 'bg-slate-800 border-slate-700 text-slate-400'}">
              射频: ${s.radio_enabled ? '开启' : '关闭'}
            </button>
            <button onclick="toggleSlotVoice(${s.slot}, 'volte', ${!s.volte})" class="px-2.5 py-1 rounded-lg border font-mono transition ${s.volte ? 'bg-cyan-500/15 border-cyan-500/35 text-cyan-300' : 'bg-slate-800 border-slate-700 text-slate-400'}">
              VoLTE: ${s.volte ? '开' : '关'}
            </button>
            <button onclick="toggleSlotVoice(${s.slot}, 'vonr', ${!s.vonr})" class="px-2.5 py-1 rounded-lg border font-mono transition ${s.vonr ? 'bg-indigo-500/20 border-indigo-500/40 text-indigo-300' : 'bg-slate-800 border-slate-700 text-slate-400'}">
              5G VoNR: ${s.vonr ? '开' : '关'}
            </button>
            <span class="text-slate-500 font-mono ml-auto">APN: ${escapeHtml((s.apn_conf && s.apn_conf.apn) || '自动默认')}</span>
          </div>

          ${probeHtml}
        </div>

        <!-- 底部核心操作按钮组 -->
        <div class="flex flex-wrap items-center gap-2 pt-2.5 border-t border-slate-800/80">
          <button onclick="probeSimSlot(${s.slot})" id="btn-probe-slot-${s.slot}" class="px-3 py-1.5 rounded-xl bg-slate-800 hover:bg-slate-700 text-cyan-300 border border-slate-700 font-semibold transition">
            🔍 检测卡槽触点 (不断网)
          </button>
          ${s.is_euicc ? `
            <button onclick="jumpToEsimTab(${s.slot})" class="px-3 py-1.5 rounded-xl bg-purple-500/20 hover:bg-purple-500/30 text-purple-200 border border-purple-500/40 font-bold transition">
              ✨ eSIM 写卡/切号
            </button>
          ` : ''}
          ${!isAct ? `
            <button onclick="switchActiveSim(${s.slot})" class="px-3 py-1.5 rounded-xl bg-emerald-500 hover:bg-emerald-400 text-black font-bold transition">
              ⚡ 切换至此卡上网
            </button>
            <button onclick="openFlashSwitchModal(${s.slot})" class="px-3 py-1.5 rounded-xl bg-amber-500/20 hover:bg-amber-500/30 text-amber-300 border border-amber-500/40 font-semibold transition" title="临时切往此卡收验证码，超时或收到短信自动切回主卡">
              ⏱️ 闪切接码
            </button>
          ` : `
            <span class="px-3 py-1.5 rounded-xl bg-emerald-500/10 text-emerald-300 border border-emerald-500/25 font-semibold">
              ✅ 当前正在承担全机流量
            </span>
          `}
          ${!s.boot_default ? `
            <button onclick="setDefaultSimSlot(${s.slot})" class="px-2.5 py-1.5 rounded-xl bg-slate-800/80 hover:bg-slate-700 text-slate-300 border border-slate-700 transition ml-auto">
              设为开机默认
            </button>
          ` : ''}
        </div>
      </div>
    `;
  }).join('');
}

async function enableDualSimHot() {
  showToast('正在启动 SIM 2 独立 AT Broker (nr4/nr5) 并开启热切就绪态...');
  const res = await apiCall('sim.enable_live');
  if (res && res.ok) {
    showToast(res.msg || '双卡在线热切通道已激活！');
    loadSimOverview(true);
  } else {
    showToast('激活失败: ' + ((res && res.msg) || ''), false);
  }
}

async function probeSimSlot(slotNum) {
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
    if (btn) { btn.disabled = false; btn.innerText = '🔍 检测卡槽触点 (不断网)'; }
  }
}

async function switchActiveSim(targetSlot) {
  const msg = `确定立即将蜂窝上网主卡热切换至【SIM ${targetSlot} (${targetSlot === 2 ? 'sipa_eth8' : 'sipa_eth0'})】吗？\n\n` +
    `• 若改装后您在卡 2 插入了流量卡，切换后全机 Wi-Fi 与 Tailscale 将立即改走卡 ${targetSlot} 流量；\n` +
    `• 安全防失联保护：若 SIM ${targetSlot} 在 45 秒内未能拨号获取 IP，系统将自动回退回原卡！`;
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
      if (fl.phase === 'done' && fl.finished_at) {
        showToast(fl.msg || '闪切接码已完成并恢复主卡网络');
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
  document.getElementById('sim-flash-target-slot').value = String(targetSlot);
  document.getElementById('sim-flash-modal').classList.remove('hidden');
}

function closeFlashSwitchModal() {
  document.getElementById('sim-flash-modal').classList.add('hidden');
}

async function submitFlashSwitch() {
  const targetSlot = parseInt(document.getElementById('sim-flash-target-slot').value, 10) || 2;
  const durationSec = parseInt(document.getElementById('sim-flash-duration').value, 10) || 120;
  const returnOnSms = document.getElementById('sim-flash-early-return').checked;
  const radioOnly = document.getElementById('sim-flash-radio-only').checked;
  return withBusy(null, async () => {
    closeFlashSwitchModal();
    showToast(`正在启动 SIM ${targetSlot} 闪切接码模式（最长 ${durationSec}s 后自动切回）...`);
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
  const res = await apiCall('sim.select', { slot: slotNum });
  if (res && res.ok) {
    showToast(`已将 SIM ${slotNum} 设为开机默认主卡`);
    loadSimOverview(false);
  } else {
    showToast('设置默认卡失败: ' + ((res && res.error) || ''), false);
  }
}

async function toggleSlotRadio(slotNum, turnOn) {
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
async function loadSlotApnForm(slotVal) {
  const sl = parseInt(slotVal, 10) || 1;
  const res = await apiCall('data.get', { slot: sl });
  if (!res || !res.ok) return;
  if (document.getElementById('apn-name')) document.getElementById('apn-name').value = res.apn || '';
  if (document.getElementById('apn-pdp') && res.pdp) document.getElementById('apn-pdp').value = res.pdp;
  if (document.getElementById('apn-auth') && res.auth) document.getElementById('apn-auth').value = res.auth;
  if (document.getElementById('apn-user')) document.getElementById('apn-user').value = res.user || '';
  if (document.getElementById('apn-pass')) document.getElementById('apn-pass').value = '';
  const passHint = document.getElementById('apn-pass-hint');
  if (passHint) passHint.innerText = res.password_set ? '(已设置密码)' : '';
  const roamCb = document.getElementById('apn-roaming');
  if (roamCb && res.roaming) {
    roamCb.checked = (Array.isArray(res.roaming.slots) && res.roaming.slots.length >= sl)
      ? !!res.roaming.slots[sl - 1]
      : !!res.roaming.allowed;
  }
}

async function loadNetworkTab() {
  loadSimOverview(false);
  loadCellularHealth(false);

  const res = await apiCall('data.get');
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
      netRoamEl.innerText = res.roaming.allowed ? '已允许' : '已关闭';
      netRoamEl.className = res.roaming.allowed ? 'font-bold text-emerald-400 mt-0.5' : 'font-bold text-amber-400 mt-0.5';
    }

    const btnData = document.getElementById('btn-toggle-data');
    if (btnData) {
      btnData.innerText = res.state === 'up' ? '数据已开启' : '数据已关闭';
      btnData.className = res.state === 'up'
        ? 'px-3 py-1 rounded-lg bg-emerald-500 text-black font-semibold text-xs transition'
        : 'px-3 py-1 rounded-lg bg-slate-800 text-slate-400 font-semibold text-xs border border-slate-700 transition';
    }

    const targetSlotEl = document.getElementById('apn-target-slot');
    const selSlot = targetSlotEl ? parseInt(targetSlotEl.value, 10) : (res.slot || 1);
    if (selSlot === (res.slot || 1) && document.getElementById('apn-name')) {
      document.getElementById('apn-name').value = res.apn || '';
      if (res.pdp) document.getElementById('apn-pdp').value = res.pdp;
      if (res.auth) document.getElementById('apn-auth').value = res.auth;
      if (document.getElementById('apn-user')) document.getElementById('apn-user').value = res.user || '';
      if (document.getElementById('apn-roaming') && res.roaming) document.getElementById('apn-roaming').checked = !!res.roaming.allowed;
    }
  }

  // 读取频段锁定 (lock.get)
  const lockRes = await apiCall('lock.get');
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
        lockBadge.className = 'px-2 py-0.5 rounded text-[10px] font-mono bg-amber-500/15 text-amber-300 border border-amber-500/30';
      } else {
        lockBadge.innerText = 'NR 全频段自动';
        lockBadge.className = 'px-2 py-0.5 rounded text-[10px] font-mono bg-cyan-500/15 text-cyan-300 border border-cyan-500/30';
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
  const apn = document.getElementById('apn-name').value.trim();
  const pdp = document.getElementById('apn-pdp').value;
  const auth = document.getElementById('apn-auth').value;
  const user = (document.getElementById('apn-user') && document.getElementById('apn-user').value.trim()) || '';
  const pass = (document.getElementById('apn-pass') && document.getElementById('apn-pass').value) || '';
  const roaming = document.getElementById('apn-roaming') ? document.getElementById('apn-roaming').checked : true;

  const req = { slot, apn, pdp, auth, user, roaming };
  if (pass) req.password = pass;

  const isAct = !simOverviewCache || simOverviewCache.active_slot === slot;
  showToast(isAct ? `正在保存 SIM ${slot} APN 并重拨生效...` : `正在预存 SIM ${slot} 专属 APN 与漫游设定 (不中断当前主卡网络)...`);
  const res = await apiCall('data.set', req);
  if (res && res.ok) {
    if (document.getElementById('apn-pass')) document.getElementById('apn-pass').value = '';
    showToast(isAct ? `SIM ${slot} APN 已应用并正在重连` : `SIM ${slot} 专属 APN 与漫游配置已保存，切换至该卡时将自动生效`);
    setTimeout(() => { loadNetworkTab(); }, isAct ? 3000 : 600);
  } else {
    showToast('保存失败: ' + (res.error || ''), false);
  }
}

// =========================================================================
// 流量统计 Tab 完整实现 (按 ICCID 独立账本 + 超额自动切备用 SIM 卡联动)
// =========================================================================
const GIB_BYTES = 1073741824;

async function loadTrafficStats() {
  const tbody = document.getElementById('traffic-history-tbody');
  if (tbody) tbody.innerHTML = '<tr><td colspan="4" class="py-4 text-center text-slate-500 font-sans">正在读取流量记录...</td></tr>';

  const [res, simOv] = await Promise.all([apiCall('traffic.get'), apiCall('sim.overview')]);
  let activeSlotObj = null;
  if (simOv && simOv.ok && Array.isArray(simOv.slots)) {
    simOverviewCache = simOv;
    activeSlotObj = simOv.slots.find(x => x.active) || null;
    const badgeEl = document.getElementById('traffic-active-sim-badge');
    if (badgeEl && activeSlotObj) {
      const nick = (activeSlotObj.profile && activeSlotObj.profile.nickname) || `SIM ${activeSlotObj.slot}`;
      const simId = (activeSlotObj.profile && activeSlotObj.profile.phone) || activeSlotObj.iccid_masked || 'ICCID未读';
      badgeEl.innerText = `当前账本绑定: ${nick} · ${simId} (${activeSlotObj.iface})`;
    }
  }

  if (res && res.traffic) {
    const t = res.traffic;
    const resetInput = document.getElementById('traffic-reset-day');
    if (resetInput) resetInput.value = t.reset_day || 1;

    const capBytes = (t.cap && t.cap.bytes) ? Number(t.cap.bytes) : 0;
    const capGb = capBytes > 0 ? +(capBytes / GIB_BYTES).toFixed(1) : 0;
    const limitInput = document.getElementById('traffic-limit-gb');
    if (limitInput) limitInput.value = capGb;

    const dailyBytes = (t.daily && t.daily.bytes) ? Number(t.daily.bytes) : 0;
    const dailyGb = dailyBytes > 0 ? +(dailyBytes / GIB_BYTES).toFixed(1) : ((activeSlotObj && activeSlotObj.profile && activeSlotObj.profile.daily_gb) || 0);
    const dailyInput = document.getElementById('traffic-daily-gb');
    if (dailyInput) dailyInput.value = dailyGb;

    const warnInput = document.getElementById('traffic-warn-pct');
    if (warnInput) warnInput.value = (t.cap && t.cap.warn) ? Number(t.cap.warn) : 80;

    const overSelect = document.getElementById('traffic-over-action');
    if (overSelect) {
      const profAct = activeSlotObj && activeSlotObj.profile && activeSlotObj.profile.over_limit_action;
      if (profAct && profAct !== 'none') {
        overSelect.value = profAct;
      } else {
        overSelect.value = (t.cap && t.cap.cut) ? 'cut_data' : 'none';
      }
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
  const resetDay = parseInt(document.getElementById('traffic-reset-day').value, 10) || 1;
  const limitGb = parseFloat(document.getElementById('traffic-limit-gb').value) || 0;
  const dailyGb = parseFloat((document.getElementById('traffic-daily-gb') && document.getElementById('traffic-daily-gb').value) || 0) || 0;
  const warnPct = Math.min(99, Math.max(50, parseInt((document.getElementById('traffic-warn-pct') && document.getElementById('traffic-warn-pct').value) || 80, 10)));
  const overAction = (document.getElementById('traffic-over-action') && document.getElementById('traffic-over-action').value) || 'none';
  const cut = overAction === 'cut_data' ? 'on' : 'off';
  const capBytes = String(Math.round(limitGb * GIB_BYTES));
  const dailyBytes = String(Math.round(dailyGb * GIB_BYTES));

  showToast('正在保存当前 SIM 卡独立流量配额与超额保护策略...');
  await apiCall('traffic.set', { key: 'reset_day', value: resetDay });
  await apiCall('traffic.set', { key: 'cap', value: capBytes });
  await apiCall('traffic.set', { key: 'daily', value: dailyBytes });
  await apiCall('traffic.set', { key: 'warn', value: warnPct });
  await apiCall('traffic.set', { key: 'cut', value: cut });
  await apiCall('traffic.set', { key: 'daily_cut', value: cut });

  const activeSlotNum = (simOverviewCache && simOverviewCache.active_slot) || 1;
  await apiCall('sim.card_save', {
    slot: activeSlotNum,
    reset_day: resetDay,
    cap_gb: limitGb,
    daily_gb: dailyGb,
    warn_pct: warnPct,
    over_limit_action: overAction,
  });

  const actLabel = overAction === 'switch_sim' ? '超额自动热切备用卡' : (overAction === 'cut_data' ? '超额断网' : '仅预警');
  showToast(`已保存: 每月${resetDay}日重置，月限 ${limitGb} GB · 策略: ${actLabel}`);
  loadTrafficStats();
  fetchOverview(true);
}

// =========================================================================
// Wi-Fi / 电源 / 系统 Tab 完整实现
// =========================================================================
let currentBlocklist = [];
let currentLanSubnet = '192.168.78.';
let currentLanPolicies = { default_group: 'PROXY', clients: [] };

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
      if (res.policies) {
        currentLanPolicies = res.policies;
        renderLanPolicies(currentLanPolicies);
      }

      // 1. 更新在线数徽章
      const badge = document.getElementById('wifi-clients-badge');
      if (badge) {
        badge.innerText = `${clients.length} 台设备在线`;
        badge.className = clients.length > 0
          ? 'px-2.5 py-0.5 rounded-full text-[11px] font-bold bg-emerald-500/15 text-emerald-400 border border-emerald-500/30'
          : 'px-2.5 py-0.5 rounded-full text-[11px] font-bold bg-slate-800 text-slate-400 border border-slate-700';
      }
      if (document.getElementById('blocklist-count')) {
        document.getElementById('blocklist-count').innerText = currentBlocklist.length;
      }

      // 2. 渲染在线终端列表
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
          container.innerHTML = clients.map(c => {
            const defGrp = (currentLanPolicies && currentLanPolicies.default_group) || 'PROXY';
            const allGroups = currentVpnNodesData && currentVpnNodesData.groups ? currentVpnNodesData.groups.map(g => g.name) : [defGrp];
            const cycleList = [...allGroups, 'DIRECT'];
            const sig = c.signal !== null ? `${c.signal} dBm` : (c.online ? '在线良好' : '租约记录');
            const sigColor = (c.signal && c.signal >= -65) ? 'text-emerald-400' : ((c.signal && c.signal >= -78) ? 'text-cyan-400' : 'text-emerald-400');
            const pGroup = c.policy_group || defGrp;
            const isCustom = pGroup !== defGrp && pGroup !== 'DIRECT';
            const groupBadge = pGroup === 'DIRECT'
              ? '<span class="px-2 py-0.5 rounded-full text-[10px] font-bold bg-emerald-500/20 text-emerald-300 border border-emerald-500/40">⚡ 纯直连</span>'
              : (isCustom
                ? `<span class="px-2 py-0.5 rounded-full text-[10px] font-bold bg-indigo-500/20 text-indigo-300 border border-indigo-500/40">🚀 ${escapeHtml(pGroup)}</span>`
                : `<span class="px-2 py-0.5 rounded-full text-[10px] font-bold bg-cyan-500/15 text-cyan-300 border border-cyan-500/30">🚀 ${escapeHtml(pGroup)}</span>`);
            const staticBadge = c.is_static
              ? '<span class="px-1.5 py-0.5 rounded text-[10px] font-mono bg-amber-500/15 text-amber-300 border border-amber-500/30">📌 固定IP</span>'
              : '<span class="px-1.5 py-0.5 rounded text-[10px] font-mono bg-slate-800 text-slate-400 border border-slate-700">动态DHCP</span>';
            const connBadge = c.active_conns > 0
              ? `<span class="px-1.5 py-0.5 rounded text-[10px] font-mono bg-emerald-500/15 text-emerald-300 border border-emerald-500/30" title="Mihomo 实时活跃连接与命中策略">⚡ ${Number(c.active_conns) || 0} 连接 · 命中:${escapeHtml(c.active_group || pGroup)}${c.active_node ? ' (' + escapeHtml(c.active_node) + ')' : ''}</span>`
              : '';
            const pendingIpNote = c.pending_rebind
              ? `<span class="text-amber-300 text-[11px]" title="已通过双 IP 映射立即按新策略分流；重连 Wi-Fi 后将切换至新固定 IP">(当前在线 IP: ${escapeHtml(c.live_ip)} 已同步分流)</span>`
              : '';
            const curIdx = cycleList.indexOf(pGroup);
            const nextGroup = cycleList[(curIdx + 1) % cycleList.length] || cycleList[0];
            const nextGroupBtnLabel = `🔄 切至 ${escapeHtml(nextGroup)}`;
            const nextGroupBtnCls = isCustom
              ? 'bg-cyan-500/15 hover:bg-cyan-500/25 text-cyan-300 border-cyan-500/30'
              : 'bg-indigo-500/20 hover:bg-indigo-500/30 text-indigo-300 border-indigo-500/40';

            return `
            <div class="p-3 sm:p-4 rounded-xl bg-slate-900/60 border border-slate-800/80 hover:border-slate-700 transition flex flex-col lg:flex-row lg:items-center justify-between gap-3">
              <div class="flex items-center gap-3">
                <div class="w-10 h-10 rounded-xl ${isCustom ? 'bg-indigo-500/15 border-indigo-500/30 text-indigo-300' : 'bg-cyan-500/10 border-cyan-500/20 text-cyan-400'} border flex items-center justify-center flex-shrink-0">
                  <svg class="w-5 h-5" fill="none" stroke="currentColor" viewBox="0 0 24 24"><path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M12 18h.01M8 21h8a2 2 0 002-2V5a2 2 0 00-2-2H8a2 2 0 00-2 2v14a2 2 0 002 2z"></path></svg>
                </div>
                <div>
                  <div class="flex flex-wrap items-center gap-1.5">
                    <span class="text-sm font-bold text-white tracking-tight">${escapeHtml(c.name || '无线终端')}</span>
                    <span class="px-1.5 py-0.2 rounded text-[10px] font-medium bg-slate-800 text-cyan-300 border border-slate-700 font-mono">${escapeHtml(c.vendor)}</span>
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
                <button type="button" onclick="quickSetClientGroup('${escapeJs(c.mac || '')}', '${escapeJs(c.ip || '')}', '${escapeJs(c.name || '')}', '${escapeJs(nextGroup)}')" class="px-2.5 py-1.5 rounded-lg border text-xs font-semibold transition ${nextGroupBtnCls}" title="一键将该终端绑定固定 IP 并切换分流组">
                  ${nextGroupBtnLabel}
                </button>
                <button type="button" onclick="prefillBindForm('${escapeJs(c.mac || '')}', '${escapeJs(c.ip || '')}', '${escapeJs(c.name || '')}', '${escapeJs(pGroup)}')" class="px-2.5 py-1.5 rounded-lg bg-slate-800 hover:bg-slate-700 text-slate-200 border border-slate-700 text-xs font-medium transition">
                  📌 固定IP/分流
                </button>
                <button type="button" onclick="kickClient('${escapeJs(c.mac || '')}', '${escapeJs(c.name || '')}')" class="px-2.5 py-1.5 rounded-lg bg-amber-500/10 hover:bg-amber-500/20 text-amber-400 border border-amber-500/30 text-xs font-medium transition">
                  踢下线
                </button>
                <button type="button" onclick="blockClient('${escapeJs(c.mac || '')}', '${escapeJs(c.name || '')}', '${escapeJs(c.ip || '')}')" class="px-2.5 py-1.5 rounded-lg bg-rose-500/10 hover:bg-rose-500/20 text-rose-400 border border-rose-500/30 text-xs font-medium transition">
                  拉黑
                </button>
              </div>
            </div>`;
          }).join('');
        }
      }

      // 3. 渲染黑名单列表
      renderBlocklist(currentBlocklist);
      if (manual) showToast(`终端列表已更新 (${clients.length} 台在线)`);
    }
  } catch (e) {
    console.error("fetchWifiClients error", e);
  }
}

function renderLanPolicies(policies) {
  const box = document.getElementById('lan-policies-list');
  if (!box) return;
  const list = (policies && policies.clients) || [];
  const defGrp = (policies && policies.default_group) || 'PROXY';
  const allGroups = currentVpnNodesData && currentVpnNodesData.groups ? currentVpnNodesData.groups.map(g => g.name) : [defGrp];
  const cycleList = [...allGroups, 'DIRECT'];
  const badge = document.getElementById('policy-rules-badge');
  if (badge) {
    badge.innerText = `已设 ${list.length} 条专属绑定 · 其余默认走 ${defGrp}`;
  }
  if (!list.length) {
    box.innerHTML = `<div class="text-slate-500 text-center py-3 bg-slate-900/30 rounded-xl border border-slate-800/50">暂无自定义固定 IP 分流规则，所有连接默认走【🚀 ${escapeHtml(defGrp)}】</div>`;
    return;
  }
  box.innerHTML = list.map(item => {
    const grp = item.group || defGrp;
    const grpBadge = grp === 'DIRECT'
      ? '<span class="px-2 py-0.5 rounded bg-emerald-500/20 text-emerald-300 border border-emerald-500/30 font-bold">⚡ 纯直连</span>'
      : `<span class="px-2 py-0.5 rounded bg-indigo-500/20 text-indigo-300 border border-indigo-500/30 font-bold">🚀 ${escapeHtml(grp)}</span>`;
    const curIdx = cycleList.indexOf(grp);
    const nextGrp = cycleList[(curIdx + 1) % cycleList.length] || cycleList[0];
    return `
      <div class="p-3 rounded-xl bg-slate-900/80 border border-slate-800 flex flex-col sm:flex-row sm:items-center justify-between gap-2">
        <div class="flex flex-wrap items-center gap-2">
          ${grpBadge}
          <span class="font-bold text-white">${escapeHtml(item.name || '绑定终端')}</span>
          <span class="font-mono text-emerald-400 font-semibold">${escapeHtml(item.ip || '未指定IP')}</span>
          ${item.mac ? `<span class="font-mono text-slate-400 text-[11px]">MAC: ${escapeHtml(item.mac)}</span>` : '<span class="text-slate-500 text-[11px]">(纯IP分流)</span>'}
        </div>
        <div class="flex items-center gap-2 self-end sm:self-auto">
          <button onclick="quickSetClientGroup('${escapeJs(item.mac || '')}', '${escapeJs(item.ip || '')}', '${escapeJs(item.name || '')}', '${escapeJs(nextGrp)}')" class="px-2.5 py-1 rounded-lg bg-slate-800 hover:bg-slate-700 text-cyan-300 border border-slate-700 transition">
            切至 ${escapeHtml(nextGrp)}
          </button>
          <button onclick="prefillBindForm('${escapeJs(item.mac || '')}', '${escapeJs(item.ip || '')}', '${escapeJs(item.name || '')}', '${escapeJs(grp)}')" class="px-2.5 py-1 rounded-lg bg-slate-800 hover:bg-slate-700 text-slate-300 border border-slate-700 transition">
            编辑
          </button>
          <button onclick="removeClientBind('${escapeJs(item.mac || '')}', '${escapeJs(item.ip || '')}')" class="px-2.5 py-1 rounded-lg bg-rose-500/10 hover:bg-rose-500/20 text-rose-400 border border-rose-500/30 transition">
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

function clearBindForm() {
  if (document.getElementById('bind-dev-name')) document.getElementById('bind-dev-name').value = '';
  if (document.getElementById('bind-dev-mac')) document.getElementById('bind-dev-mac').value = '';
  if (document.getElementById('bind-dev-ip')) document.getElementById('bind-dev-ip').value = '';
}

function prefillBindForm(mac, ip, name, group) {
  if (document.getElementById('bind-dev-name')) document.getElementById('bind-dev-name').value = name || '';
  if (document.getElementById('bind-dev-mac')) document.getElementById('bind-dev-mac').value = mac || '';
  if (document.getElementById('bind-dev-ip')) document.getElementById('bind-dev-ip').value = ip || `${currentLanSubnet}10`;
  const sel = document.getElementById('bind-dev-group');
  if (sel && group) {
    if (!Array.from(sel.options).some(o => o.value === group)) {
      const opt = document.createElement('option');
      opt.value = group;
      opt.textContent = `🚀 ${group}`;
      sel.appendChild(opt);
    }
    sel.value = group;
  }
  const card = document.getElementById('lan-policy-card');
  if (card) card.scrollIntoView({ behavior: 'smooth', block: 'center' });
}

async function quickSetClientGroup(mac, ip, name, group) {
  return withBusy(null, async () => {
    if (!ip && mac) {
      ip = `${currentLanSubnet}${Math.floor(10 + Math.random() * 80)}`;
    }
    showToast(`正在将【${name || ip || mac}】设为固定 IP (${ip}) 并分配至【${group}】...`);
    const res = await fetchJson('/api/lan/bind', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        mac,
        ip,
        name,
        group,
        static_dhcp: !!mac,
        reconnect: false
      })
    });
    if (res && res.ok) {
      showToast(res.msg || '分流策略已生效');
      fetchWifiClients(false);
    } else {
      showToast('设置失败: ' + ((res && (res.error || res.detail)) || ''), false);
    }
  }, '', `lan.quick_bind:${mac || ip}`);
}

async function submitClientBind() {
  const name = (document.getElementById('bind-dev-name').value || '').trim();
  const mac = (document.getElementById('bind-dev-mac').value || '').trim().toLowerCase();
  const ip = (document.getElementById('bind-dev-ip').value || '').trim();
  const group = document.getElementById('bind-dev-group').value || 'PROXY';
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
        reconnect
      })
    });
    if (res && res.ok) {
      showToast(res.msg || '固定 IP 与策略组分流已生效');
      clearBindForm();
      fetchWifiClients(false);
    } else {
      showToast('保存失败: ' + ((res && (res.error || res.detail)) || ''), false);
    }
  }, '保存中...', 'lan.bind');
}

async function removeClientBind(mac, ip) {
  if (!confirm(`确定移除设备 (${mac || ip}) 的固定 IP 与策略组绑定吗？移除后将恢复默认策略组。`)) return;
  return withBusy(null, async () => {
    showToast('正在移除绑定并更新分流规则...');
    const res = await fetchJson('/api/lan/unbind', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ mac, ip })
    });
    if (res && res.ok) {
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
    <div class="p-2.5 rounded-lg bg-slate-900 border border-slate-800 flex items-center justify-between text-xs">
      <div>
        <div class="font-bold text-slate-200">${escapeHtml(b.name || '已封禁设备')}</div>
        <div class="text-[11px] text-slate-500 font-mono">${escapeHtml(b.mac || '')} · 拦截于 ${escapeHtml(b.time || '--')}</div>
      </div>
      <button type="button" onclick="unblockClient('${escapeJs(b.mac || '')}')" class="px-2.5 py-1 rounded bg-slate-800 hover:bg-slate-700 text-cyan-400 border border-slate-700 text-xs transition">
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
      ['149', '149 (5745 MHz · 高功率穿墙推荐)'],
      ['153', '153 (5765 MHz · 80MHz 高频)'],
      ['157', '157 (5785 MHz · 80MHz 高频)'],
      ['161', '161 (5805 MHz · 80MHz 高频)'],
      ['165', '165 (5825 MHz · 20MHz 独立)'],
      ['36', '36 (5180 MHz · 室内低频)'],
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
  loadNfcStatus(false);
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
        chBadge.className = 'px-2 py-0.5 rounded text-[10px] font-mono bg-emerald-500/15 text-emerald-300 border border-emerald-500/30';
      } else {
        chBadge.innerText = '已休眠关闭 (5G蜂窝仍在线)';
        chBadge.className = 'px-2 py-0.5 rounded text-[10px] font-mono bg-slate-800 text-slate-400 border border-slate-700';
      }
    }
    const btn = document.getElementById('btn-wifi-toggle');
    if (btn) {
      btn.innerText = res.enabled ? '🟢 Wi-Fi 已开启 (点此关热点省电)' : '⚪ Wi-Fi 已关闭 (点此开启热点)';
      btn.className = res.enabled
        ? 'px-3 py-1.5 rounded-lg bg-emerald-500 hover:bg-emerald-400 text-black font-semibold text-xs transition shrink-0'
        : 'px-3 py-1.5 rounded-lg bg-slate-800 hover:bg-slate-700 text-cyan-300 font-semibold text-xs border border-slate-700 transition shrink-0';
    }
  }
}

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
      ? 'px-3 py-1 rounded-lg bg-emerald-500 hover:bg-emerald-400 text-black font-semibold text-xs transition'
      : 'px-3 py-1 rounded-lg bg-slate-800 hover:bg-slate-700 text-slate-400 font-semibold text-xs border border-slate-700 transition';
  }
  if (hintEl) {
    hintEl.innerText = rfOn
      ? '当前射频已开启：手机贴近机身即可读取标签（修改热点名称或密码后自动同步）'
      : '当前射频已静默关闭：手机贴近无任何响应（防公共场合他人碰机连网）';
  }
  if (syncBadge) {
    if (st.mode === 'wifi' && st.in_sync) {
      syncBadge.innerText = '已同步当前热点';
      syncBadge.className = 'px-2 py-0.5 rounded text-[11px] font-medium bg-emerald-500/10 text-emerald-400 border border-emerald-500/20';
    } else if (st.mode === 'wifi') {
      syncBadge.innerText = 'Wi-Fi 一碰连模式';
      syncBadge.className = 'px-2 py-0.5 rounded text-[11px] font-medium bg-cyan-500/10 text-cyan-400 border border-cyan-500/20';
    } else if (st.mode === 'url' || st.mode === 'text') {
      syncBadge.innerText = st.mode === 'url' ? '自定义网址模式' : '纯文本模式';
      syncBadge.className = 'px-2 py-0.5 rounded text-[11px] font-medium bg-amber-500/10 text-amber-300 border border-amber-500/20';
      const modeSel = document.getElementById('nfc-custom-mode');
      const valInput = document.getElementById('nfc-custom-val');
      if (modeSel) modeSel.value = st.mode;
      if (valInput && st.value && !valInput.value) valInput.value = st.value;
    } else {
      syncBadge.innerText = '空白标签';
      syncBadge.className = 'px-2 py-0.5 rounded text-[11px] font-medium bg-slate-800 text-slate-400 border border-slate-700';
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

async function saveWifiConfig() {
  const ssid = document.getElementById('wifi-ssid').value.trim();
  const pass = document.getElementById('wifi-pass').value;
  const band = document.getElementById('wifi-band').value;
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
      document.getElementById('wifi-pass').value = '';
      setTimeout(() => { loadWifiTab(); loadNfcStatus(true); }, 3500);
    } else {
      showToast('保存失败: ' + ((res && (res.detail || res.error)) || ''), false);
    }
  }, '保存中...', 'wifi.set');
}

async function toggleWifiPower() {
  return withBusy('btn-wifi-toggle', async () => {
    const btn = document.getElementById('btn-wifi-toggle');
    const isUp = btn && btn.innerText.includes('已开启');
    showToast(isUp ? '正在关闭 Wi-Fi 射频省电（5G 蜂窝保持在线）...' : '正在唤醒开启 Wi-Fi 热点...');
    await apiCall('wifi.power', { state: isUp ? 'off' : 'on' });
    setTimeout(loadWifiTab, 2500);
  }, '切换中...', 'wifi.power');
}

async function scanWifiNetworks() {
  const box = document.getElementById('wifi-scan-results');
  box.innerHTML = '<div class="text-slate-400 text-center py-4 animate-pulse">正在请求无线网卡扫描周围 Wi-Fi...</div>';
  const res = await apiCall('wificlient.scan');
  let networks = (res && res.networks) || [];
  if (!networks.length && res && res.text) {
    const lines = res.text.trim().split('\n').slice(1);
    networks = lines.map(line => {
      const parts = line.trim().split(/\t+/);
      if (parts.length >= 5) {
        return { bssid: parts[0], freq: parts[1], signal: parts[2], flags: parts[3], ssid: parts.slice(4).join(' ') };
      }
      return null;
    }).filter(x => x && x.ssid);
  }
  if (networks.length) {
    box.innerHTML = networks.map(n => `
      <div class="p-2.5 bg-slate-900 border border-slate-800 rounded-xl flex items-center justify-between text-xs">
        <div>
          <div class="font-bold text-white">${escapeHtml(n.ssid)}</div>
          <div class="text-[11px] text-slate-400 font-mono">${escapeHtml(n.bssid || '')} · 信号: ${escapeHtml(n.signal || '--')} dBm</div>
        </div>
        <button onclick="promptJoinWifi('${escapeJs(n.ssid)}')" class="px-2.5 py-1 bg-cyan-600 hover:bg-cyan-500 text-black font-bold rounded-lg text-xs">连接</button>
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
          <button onclick="submitManualJoinWifi()" class="px-3 py-1.5 bg-cyan-600 hover:bg-cyan-500 text-black font-bold rounded-lg text-xs shrink-0">连接中继</button>
        </div>
      </div>
    `;
  }
}

async function submitManualJoinWifi() {
  const ssid = (document.getElementById('manual-join-ssid')?.value || '').trim();
  const psk = document.getElementById('manual-join-psk')?.value || '';
  if (!ssid) return showToast('请输入上级 Wi-Fi 名称 (SSID)', false);
  showToast(`正在配置连接上级 Wi-Fi: ${ssid}...`);
  const req = { ssid };
  if (psk) req.psk = psk;
  const res = await apiCall('wificlient.join', req);
  if (res && res.ok) {
    showToast(`已成功连接至 ${ssid}`);
  } else {
    showToast('连接失败: ' + ((res && (res.detail || res.error)) || ''), false);
  }
}

async function promptJoinWifi(ssid) {
  const psk = prompt(`请输入 Wi-Fi【${ssid}】的密码（开放网络留空）：`, '');
  if (psk === null) return;
  showToast(`正在连接上级 Wi-Fi: ${ssid}...`);
  const req = { ssid };
  if (psk) req.psk = psk;
  const res = await apiCall('wificlient.join', req);
  if (res && res.ok) {
    showToast(`已成功连接至 ${ssid}`);
  } else {
    showToast('连接失败: ' + ((res && (res.detail || res.error)) || ''), false);
  }
}

function renderBatteryStatus(b, prefix) {
  const badge = document.getElementById(prefix + '-bat-badge');
  const status = document.getElementById(prefix + '-bat-status');
  if (status) status.innerText = b.status_text || '充电状态未知';
  if (badge) {
    const tone = b.charging === true ? 'emerald' : (b.state === 'full' || b.state === 'draining') ? 'cyan' : b.state === 'unknown' ? 'slate' : 'amber';
    const colors = {
      emerald: 'bg-emerald-500/15 text-emerald-400 border-emerald-500/30',
      cyan: 'bg-cyan-500/15 text-cyan-400 border-cyan-500/30',
      amber: 'bg-amber-500/15 text-amber-400 border-amber-500/30',
      slate: 'bg-slate-800 text-slate-400 border-slate-700'
    };
    badge.className = 'shrink-0 whitespace-nowrap px-2 py-1 rounded-full text-xs font-semibold flex items-center gap-1.5 border ' + colors[tone];
    badge.title = b.detail_text || '等待硬件状态';
    const dot = badge.querySelector('span');
    if (dot && dot !== status) dot.className = 'w-1.5 h-1.5 rounded-full bg-current' + ((b.charging === true || b.state === 'draining') ? ' animate-pulse' : '');
  }
  const detail = prefix === 'pwr' ? document.getElementById('pwr-bat-detail') : null;
  if (detail) detail.innerText = b.detail_text || '等待硬件状态';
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

// =========================================================================
// Phase 2: 实体 eUICC (9eSIM / ESTK / 5ber / 英飞凌小白卡) 扫码写卡与多号管理
// =========================================================================
let esimOverviewCache = null;
let jsqrLoadPromise = null;

function getSelectedEsimSlot() {
  const sel = document.getElementById('esim-slot-select');
  return sel ? Number(sel.value || 2) : 2;
}

function jumpToEsimTab(slotNum = 2) {
  const sel = document.getElementById('esim-slot-select');
  if (sel) sel.value = String(slotNum || 2);
  switchTab('esim');
}

function onEsimSlotChange() {
  loadEsimOverview(true);
}

function copyEsimEid() {
  const eid = esimOverviewCache && esimOverviewCache.chip && esimOverviewCache.chip.eid;
  if (!eid) return showToast('尚未读取到芯片 EID，请先点击刷新', false);
  copyToClipboard(eid, '32位卡片 EID');
}

function ensureJsQrLoaded() {
  if (typeof window.jsQR === 'function') return Promise.resolve(window.jsQR);
  if (jsqrLoadPromise) return jsqrLoadPromise;
  jsqrLoadPromise = new Promise((resolve, reject) => {
    const sc = document.createElement('script');
    sc.src = '/jsqr.min.js?v=140';
    sc.async = true;
    sc.onload = () => {
      if (typeof window.jsQR === 'function') resolve(window.jsQR);
      else reject(new Error('jsQR 初始化失败'));
    };
    sc.onerror = () => {
      jsqrLoadPromise = null;
      reject(new Error('加载本地 jsqr.min.js 失败'));
    };
    document.head.appendChild(sc);
  });
  return jsqrLoadPromise;
}

async function decodeQrFromFile(file) {
  if (!file || !file.type.startsWith('image/')) {
    return showToast('请选择或粘贴有效的二维码图片文件', false);
  }
  const stEl = document.getElementById('esim-qr-status');
  if (stEl) {
    stEl.innerText = '⏳ 正在浏览器本地识别二维码...';
    stEl.className = 'text-[11px] text-cyan-300 font-mono';
  }

  try {
    let decodedText = '';

    // 1. 优先尝试浏览器原生硬件加速 BarcodeDetector (若支持)
    if ('BarcodeDetector' in window && typeof createImageBitmap === 'function') {
      try {
        const detector = new BarcodeDetector({ formats: ['qr_code'] });
        const bmp = await createImageBitmap(file);
        const hits = await detector.detect(bmp);
        if (bmp.close) bmp.close();
        if (hits && hits.length && hits[0].rawValue) {
          decodedText = String(hits[0].rawValue).trim();
        }
      } catch (e) {}
    }

    // 2. 离线本地兜底：懒加载 /jsqr.min.js 多尺度像素扫描 (兼容 Safari / Firefox / HTTP 环境与深色反色码)
    if (!decodedText) {
      const jsQR = await ensureJsQrLoaded();
      const imgUrl = URL.createObjectURL(file);
      try {
        const img = await new Promise((res, rej) => {
          const im = new Image();
          im.onload = () => res(im);
          im.onerror = () => rej(new Error('图片解码失败'));
          im.src = imgUrl;
        });
        const scales = [1.0, 0.65, 0.4, 1.5];
        const canvas = document.createElement('canvas');
        const ctx = canvas.getContext('2d', { willReadFrequently: true });
        for (const scale of scales) {
          const w = Math.max(80, Math.min(1800, Math.round(img.naturalWidth * scale)));
          const h = Math.max(80, Math.min(1800, Math.round(img.naturalHeight * scale)));
          canvas.width = w;
          canvas.height = h;
          ctx.drawImage(img, 0, 0, w, h);
          const imgData = ctx.getImageData(0, 0, w, h);
          const hit = jsQR(imgData.data, w, h, { inversionAttempts: 'attemptBoth' });
          if (hit && hit.data) {
            decodedText = String(hit.data).trim();
            break;
          }
        }
      } finally {
        URL.revokeObjectURL(imgUrl);
      }
    }

    if (!decodedText) {
      if (stEl) {
        stEl.innerText = '⚠️ 未能从图片中识别出二维码，请裁剪放大二维码区域重试，或直接粘贴下方激活码文字';
        stEl.className = 'text-[11px] text-amber-300';
      }
      return showToast('未在图片中识别到有效二维码，请裁剪二维码区域重试', false);
    }

    const lpaEl = document.getElementById('esim-lpa-input');
    if (lpaEl) lpaEl.value = decodedText;
    onEsimLpaInput(true);
    if (stEl) {
      stEl.innerText = `✅ 二维码识别成功！已自动解析填入 SM-DP+ 服务器与激活码`;
      stEl.className = 'text-[11px] text-emerald-400 font-semibold';
    }
    showToast('二维码识别成功，核对备注后点击底部写入即可！');
  } catch (err) {
    if (stEl) {
      stEl.innerText = '❌ 二维码识别异常: ' + (err.message || err);
      stEl.className = 'text-[11px] text-rose-400';
    }
    showToast('二维码识别失败: ' + (err.message || err), false);
  }
}

function onEsimQrFileSelect(ev) {
  const f = ev.target && ev.target.files && ev.target.files[0];
  if (f) decodeQrFromFile(f);
  if (ev.target) ev.target.value = '';
}

function onEsimQrDragOver(ev) {
  ev.preventDefault();
  ev.currentTarget.classList.add('border-cyan-400', 'bg-cyan-950/30');
}

function onEsimQrDragLeave(ev) {
  ev.preventDefault();
  ev.currentTarget.classList.remove('border-cyan-400', 'bg-cyan-950/30');
}

function onEsimQrDrop(ev) {
  ev.preventDefault();
  ev.currentTarget.classList.remove('border-cyan-400', 'bg-cyan-950/30');
  const f = ev.dataTransfer && ev.dataTransfer.files && ev.dataTransfer.files[0];
  if (f) decodeQrFromFile(f);
}

// 支持在「eSIM 工作台」直接 Ctrl+V 粘贴剪贴板二维码截图（自动切到写卡页）
document.addEventListener('paste', ev => {
  const panel = document.getElementById('panel-esim');
  if (!panel || panel.classList.contains('hidden')) return;
  const items = ev.clipboardData && ev.clipboardData.items;
  if (!items) return;
  for (let i = 0; i < items.length; i++) {
    if (items[i].type && items[i].type.startsWith('image/')) {
      const blob = items[i].getAsFile();
      if (blob) {
        ev.preventDefault();
        switchEsimSubtab('install');
        decodeQrFromFile(blob);
        return;
      }
    }
  }
});

function onEsimLpaInput(fromQr = false) {
  const raw = (document.getElementById('esim-lpa-input')?.value || '').trim();
  if (!raw) return;
  const body = raw.toUpperCase().startsWith('LPA:') ? raw.slice(4) : raw;
  if (body.startsWith('1$')) {
    const parts = body.split('$');
    const smdp = (parts[1] || '').trim();
    const mid = (parts[2] || '').trim();
    const reqCc = (parts[4] || '').trim() === '1';
    if (document.getElementById('esim-smdp-input')) document.getElementById('esim-smdp-input').value = smdp;
    if (document.getElementById('esim-mid-input')) document.getElementById('esim-mid-input').value = mid;
    if (reqCc && fromQr) {
      showToast('提示：该二维码标记需要输入确认码 (Confirmation Code)，请留意邮件说明', false);
      document.getElementById('esim-cc-input')?.focus();
    }
  }
}

function syncLpaFromParts() {
  const smdp = (document.getElementById('esim-smdp-input')?.value || '').trim().replace(/^https?:\/\//i, '').replace(/\/+$/, '');
  const mid = (document.getElementById('esim-mid-input')?.value || '').trim();
  const lpaEl = document.getElementById('esim-lpa-input');
  if (lpaEl) {
    lpaEl.value = smdp ? `LPA:1$${smdp}$${mid}` : '';
  }
}

function clearEsimForm() {
  ['esim-lpa-input', 'esim-smdp-input', 'esim-mid-input', 'esim-nick-input', 'esim-cc-input'].forEach(id => {
    const el = document.getElementById(id);
    if (el) el.value = '';
  });
  const stEl = document.getElementById('esim-qr-status');
  if (stEl) {
    stEl.innerText = '100% 浏览器本地离线解码，二维码图片不会上传至任何第三方';
    stEl.className = 'text-[11px] text-slate-400';
  }
}

async function loadSimKeepalive(reRenderOverview = false) {
  const res = await apiCall('vowifi.keepalive_list', {});
  if (res && res.ok && Array.isArray(res.items)) {
    const mp = {};
    res.items.forEach(it => {
      if (it && it.iccid_masked) mp[it.iccid_masked] = it;
    });
    vowifiKeepaliveMap = mp;
    if (reRenderOverview && esimOverviewCache && esimOverviewCache.ok) {
      renderEsimOverview(esimOverviewCache);
    }
  }
}

let keepaliveModalTarget = { iccid: '', title: '', iccidMasked: '', phone: '' };

function openKeepaliveModal(iccid, title, iccidMasked, phone = '') {
  const cur = vowifiKeepaliveMap[iccidMasked] || {};
  const profList = (esimOverviewCache && Array.isArray(esimOverviewCache.profiles)) ? esimOverviewCache.profiles : [];
  const tail = (iccidMasked || iccid || '').slice(-4);
  const matchedProf = profList.find(p => (
    (iccid && p.iccid === iccid)
    || (iccidMasked && p.iccid_masked === iccidMasked)
    || (tail && p.iccid_masked && p.iccid_masked.endsWith(tail))
  ));
  const resolvedPhone = String(phone || cur.phone || (matchedProf && matchedProf.phone) || '').trim();
  keepaliveModalTarget = {
    iccid: iccid || iccidMasked || '',
    title: title || 'eSIM 号码',
    iccidMasked: iccidMasked || iccid || '',
    phone: resolvedPhone,
  };
  const today = new Date().toISOString().slice(0, 10);
  const titleEl = document.getElementById('keepalive-modal-title');
  const subEl = document.getElementById('keepalive-modal-subtitle');
  const enEl = document.getElementById('keepalive-modal-enabled');
  const daysEl = document.getElementById('keepalive-modal-days');
  const lastEl = document.getElementById('keepalive-modal-last');
  const noteEl = document.getElementById('keepalive-modal-note');
  if (titleEl) titleEl.innerText = `📅 设置「${keepaliveModalTarget.title}」保号提醒`;
  if (subEl) {
    subEl.innerText = resolvedPhone
      ? `📞 ${resolvedPhone} · ICCID …${tail || '--'}`
      : `未录入号码 · ICCID: ${keepaliveModalTarget.iccidMasked || '--'}`;
  }
  if (enEl) enEl.checked = cur.enabled !== false;
  if (daysEl) daysEl.value = String(cur.cycle_days || 180);
  if (lastEl) lastEl.value = String(cur.last_activity || today).slice(0, 10);
  if (noteEl) noteEl.value = String(cur.note || '');
  const modal = document.getElementById('keepalive-modal');
  if (modal) modal.classList.remove('hidden');
}

function closeKeepaliveModal() {
  const modal = document.getElementById('keepalive-modal');
  if (modal) modal.classList.add('hidden');
}

function setKeepaliveQuickDays(days) {
  const daysEl = document.getElementById('keepalive-modal-days');
  if (daysEl) daysEl.value = String(days);
}

async function saveKeepaliveModal() {
  const cycle = parseInt(document.getElementById('keepalive-modal-days')?.value || '180', 10);
  if (!Number.isFinite(cycle) || cycle < 7 || cycle > 730) {
    showToast('保号周期需在 7~730 天之间', false);
    return;
  }
  const actRaw = (document.getElementById('keepalive-modal-last')?.value || '').trim();
  const enabled = !!document.getElementById('keepalive-modal-enabled')?.checked;
  const note = (document.getElementById('keepalive-modal-note')?.value || '').trim();
  const res = await apiCall('vowifi.keepalive_set', {
    iccid: keepaliveModalTarget.iccid || keepaliveModalTarget.iccidMasked,
    label: keepaliveModalTarget.title,
    cycle_days: cycle,
    last_activity: actRaw,
    note,
    enabled,
  });
  if (res && res.ok) {
    closeKeepaliveModal();
    showToast(res.msg || '保号提醒已保存');
    await loadSimKeepalive(true);
  } else {
    showToast((res && res.error) || '保存保号提醒失败', false);
  }
}

async function promptSimKeepalive(iccid, title, iccidMasked) {
  openKeepaliveModal(iccid, title, iccidMasked);
}

async function saveEsimDefaultSmdp() {
  const slot = getSelectedEsimSlot();
  const inp = document.getElementById('esim-default-smdp-input');
  const smdp = (inp ? inp.value : '').trim().replace(/^https?:\/\//i, '').replace(/\/+$/, '');
  if (!smdp) {
    showToast('请输入有效的默认 SM-DP+ 服务器域名', false);
    return;
  }
  showToast(`正在更新 SIM ${slot} 芯片默认 SM-DP+ 地址...`);
  const res = await apiCall('euicc.set_smdp', { slot, smdp });
  if (res && res.ok) {
    showToast(res.msg || `已保存默认 SM-DP+: ${res.default_smdp || smdp}`);
    loadEsimOverview(true);
  } else {
    showToast((res && res.error) || '修改默认 SM-DP+ 失败', false);
  }
}

async function touchSimKeepalive(iccidMasked, title) {
  const res = await apiCall('vowifi.keepalive_touch', { iccid: iccidMasked, note: 'webui_manual_touch' });
  if (res && res.ok) {
    showToast(`已为「${title}」打卡刷新今日保号周期`);
    await loadSimKeepalive(true);
  } else {
    showToast((res && res.error) || '打卡失败', false);
  }
}

async function resetStandbyEsimSlot() {
  const slot = getSelectedEsimSlot();
  if (!confirm(`确认软复位待机卡槽 SIM ${slot}（AT+CFUN=0 -> AT+SFUN=2）？仅用于唤醒偶发无响应的副卡，不会影响主卡上网。`)) return;
  return withBusy('btn-esim-sim-reset', async () => {
    showToast(`正在复位 SIM ${slot} 待机卡槽...`);
    const res = await apiCall('euicc.sim_reset', { slot });
    if (res && res.ok) {
      showToast(res.msg || `SIM ${slot} 复位完成`);
      if (res.overview && res.overview.ok) {
        esimOverviewCache = res.overview;
        renderEsimOverview(res.overview);
      } else {
        loadEsimOverview(true);
      }
    } else {
      showToast((res && res.error) || '复位失败', false);
    }
  }, '⏳ 复位中...', 'euicc.sim_reset');
}

async function loadEsimOverview(force = false) {
  const slot = getSelectedEsimSlot();
  const btn = document.getElementById('btn-esim-refresh');
  if (btn && force) { btn.disabled = true; btn.innerText = '⏳ 读取芯片中...'; }
  try {
    loadSimKeepalive(true);
    if (!Object.keys(vowifiPoliciesCache).length || force) {
      apiCall('vowifi.status', {}).then(vs => {
        if (vs && vs.ok && vs.config && vs.config.card_policies) {
          vowifiPoliciesCache = vs.config.card_policies;
          if (esimOverviewCache && esimOverviewCache.ok) renderEsimOverview(esimOverviewCache);
        }
      }).catch(() => {});
    }
    const res = await apiCall('euicc.overview', { slot, force: !!force });
    if (res && res.ok) {
      esimOverviewCache = res;
      renderEsimOverview(res);
      if (force) showToast(`SIM ${slot} eUICC 芯片与号码列表已刷新`);
    } else {
      esimOverviewCache = null;
      renderEsimErrorState(slot, (res && res.error) || '当前卡槽未检测到 eUICC 白卡芯片');
      if (force) showToast((res && res.error) || '未检测到 eUICC 芯片', false);
    }
  } finally {
    if (btn) { btn.disabled = false; btn.innerText = '🔄 刷新'; }
  }
}

function renderEsimErrorState(slot, errMsg) {
  const badge = document.getElementById('esim-chip-badge');
  if (badge) {
    badge.innerText = `SIM ${slot} 未检出 eUICC`;
    badge.className = 'px-2.5 py-0.5 rounded-full text-[11px] font-mono bg-rose-500/15 text-rose-300 border border-rose-500/30';
  }
  const eidEl = document.getElementById('esim-eid-text');
  if (eidEl) eidEl.innerText = '未检测到 ISD-R 容器';
  const listEl = document.getElementById('esim-profiles-list');
  if (listEl) {
    listEl.innerHTML = `
      <div class="p-6 rounded-2xl bg-rose-950/20 border border-rose-500/30 text-center space-y-2">
        <div class="text-rose-300 font-bold text-sm">⚠️ SIM ${slot} 当前不可管理 eSIM</div>
        <div class="text-slate-400 text-xs font-mono">${escapeHtml(errMsg)}</div>
        <div class="text-[11px] text-slate-500">请确认已在上方下拉框选择插有小白卡 / 9eSIM / ESTK 的卡槽（默认为改装后的 SIM 2）。</div>
      </div>
    `;
  }
}

function renderEsimOverview(res) {
  if (res && res.ok) esimOverviewCache = res;
  const chip = res.chip || {};
  const cap = chip.capacity || {};
  const profiles = Array.isArray(res.profiles) ? res.profiles : [];
  const notifs = Array.isArray(res.notifications) ? res.notifications : [];

  const badge = document.getElementById('esim-chip-badge');
  if (badge) {
    badge.innerText = `✅ SIM ${res.slot} 就绪 · ${cap.tier_label || 'eUICC 白卡'}`;
    badge.className = 'px-2.5 py-0.5 rounded-full text-[11px] font-mono bg-emerald-500/15 text-emerald-300 border border-emerald-500/30';
  }

  const navCnt = document.getElementById('nav-esim-count');
  if (navCnt) {
    navCnt.innerText = String(profiles.length);
    navCnt.classList.remove('hidden');
  }

  if (document.getElementById('esim-eid-text')) {
    document.getElementById('esim-eid-text').innerText = chip.eid || '--';
  }
  if (document.getElementById('esim-cert-sub')) {
    document.getElementById('esim-cert-sub').innerText = `GSMA 根证书: ${chip.ci_count || 1} 组 · 主网流量卡: SIM ${res.active_data_slot || 1}`;
  }
  if (document.getElementById('esim-free-kb')) {
    document.getElementById('esim-free-kb').innerText = `${cap.free_kb != null ? cap.free_kb : '--'} KB 剩余`;
  }
  const bar = document.getElementById('esim-cap-bar');
  if (bar) {
    const freePct = cap.total_kb_est > 0 ? Math.max(3, Math.min(100, 100 - Number(cap.used_pct_est || 0))) : 100;
    bar.style.width = `${freePct}%`;
  }
  if (document.getElementById('esim-tier-hint')) {
    document.getElementById('esim-tier-hint').innerText = `${cap.tier_label || ''} · 约可再写 ${cap.est_profiles_remaining || 0} 个号码`;
  }
  if (document.getElementById('esim-prof-count')) {
    document.getElementById('esim-prof-count').innerText = String(profiles.length);
  }
  if (document.getElementById('esim-tab-prof-count')) {
    document.getElementById('esim-tab-prof-count').innerText = String(profiles.length);
  }
  const enabledProf = profiles.find(p => p.enabled);
  const activeProfName = enabledProf
    ? (enabledProf.nickname || enabledProf.provider || enabledProf.iccid_masked)
    : (profiles.length ? '全部停用' : '空白白卡');
  if (document.getElementById('esim-active-prof-hint')) {
    document.getElementById('esim-active-prof-hint').innerText = enabledProf
      ? `当前启用: ${activeProfName}`
      : (profiles.length ? '当前全部处于停用状态' : '全新空卡 (出厂占位态)');
  }
  const heroCardEl = document.getElementById('esim-hero-active-card');
  if (heroCardEl) {
    heroCardEl.innerText = enabledProf
      ? `${(enabledProf.region && enabledProf.region.flag) || '💳'} ${activeProfName}`
      : `SIM ${res.slot}: ${activeProfName}`;
  }
  const heroMsisdnBtn = document.getElementById('esim-hero-msisdn');
  if (heroMsisdnBtn) {
    const fallbackNum = enabledProf && enabledProf.phone ? String(enabledProf.phone).trim() : '';
    const vowifiNum = (vowifiLastStatusObj && vowifiLastStatusObj.msisdn) ? String(vowifiLastStatusObj.msisdn).trim() : '';
    const showNum = vowifiNum || fallbackNum;
    if (showNum) {
      heroMsisdnBtn.textContent = `📞 ${showNum}`;
      heroMsisdnBtn.classList.remove('hidden');
    } else {
      heroMsisdnBtn.classList.add('hidden');
    }
  }
  const defSmdpEl = document.getElementById('esim-default-smdp-input');
  if (defSmdpEl && document.activeElement !== defSmdpEl) {
    defSmdpEl.value = chip.default_smdp || '';
  }
  if (document.getElementById('esim-sas-text')) {
    document.getElementById('esim-sas-text').innerText = chip.sas_accreditation || 'Standard eUICC';
  }
  if (document.getElementById('esim-svn-text')) {
    document.getElementById('esim-svn-text').innerText = `SGP.22 v${chip.svn || '2.2'} · FW v${chip.firmware_ver || '--'}`;
  }

  // 渲染下载状态条
  if (res.download) {
    renderEsimDownloadBanner(res.download);
    if (res.download.running) startEsimDownloadPolling();
  }

  // 渲染号码列表
  const listEl = document.getElementById('esim-profiles-list');
  if (listEl) {
    if (!profiles.length) {
      listEl.innerHTML = `
        <div class="xl:col-span-2 p-6 rounded-2xl bg-slate-900/55 border border-slate-800/80 text-center space-y-3">
          <div class="text-2xl">✨</div>
          <div class="text-white font-bold text-sm">这是一张全新的空白大容量白卡 (${escapeHtml(cap.free_kb || '--')} KB 可用)</div>
          <div class="text-slate-400 text-xs max-w-md mx-auto leading-relaxed">
            可直接按 <kbd class="px-1.5 py-0.5 rounded bg-slate-800 border border-slate-700 font-mono text-[10px]">Ctrl+V</kbd> 粘贴运营商 eSIM 二维码截图，或切换到「写卡与回执」上传二维码并免读卡器写入 SIM ${Number(res.slot) || 2}。
          </div>
          <button type="button" onclick="switchEsimSubtab('install')" class="px-4 py-2 rounded-xl bg-gradient-to-r from-purple-600 to-cyan-500 hover:from-purple-500 hover:to-cyan-400 text-white font-bold text-xs transition">
            + 立即写入首个 eSIM 号码 →
          </button>
        </div>
      `;
    } else {
      listEl.innerHTML = profiles.map(p => {
        const isEn = !!p.enabled;
        const reg = p.region || { flag: '🌍', name: '海外' };
        const title = p.nickname || p.provider || p.profile_name || 'eSIM Profile';
        const subTitle = p.nickname ? `${p.provider || ''} · ${p.profile_name || ''}` : (p.profile_name || '');
        const borderCls = isEn
          ? 'border-emerald-500/50 bg-gradient-to-br from-slate-900/95 to-emerald-950/20 shadow-md shadow-emerald-950/20'
          : 'border-slate-800 bg-slate-900/70 hover:border-slate-700';
        const stateBadge = isEn
          ? '<span class="px-2 py-0.5 rounded-full text-[10px] font-bold bg-emerald-500 text-black">🟢 已启用</span>'
          : '<span class="px-2 py-0.5 rounded-full text-[10px] font-medium bg-slate-800 text-slate-400 border border-slate-700">⚪ 已停用</span>';
        const pol = vowifiPoliciesCache[p.iccid_masked] || null;
        const polBadge = pol
          ? `<button type="button" onclick="switchEsimSubtab('vowifi')" class="px-1.5 py-0.5 rounded text-[10px] font-mono bg-purple-500/15 hover:bg-purple-500/25 text-purple-300 border border-purple-500/30 transition" title="查看或调整 VoWiFi 策略">📶 ${escapeHtml(pol.preset || 'VoWiFi')}</button>`
          : '';
        const ka = vowifiKeepaliveMap[p.iccid_masked] || null;
        let kaBadge = '';
        if (ka && ka.enabled) {
          const kaCls = ka.days_left <= 3
            ? 'bg-rose-500/15 text-rose-300 border-rose-500/35'
            : (ka.days_left <= 15 ? 'bg-amber-500/15 text-amber-300 border-amber-500/35' : 'bg-emerald-500/15 text-emerald-300 border-emerald-500/30');
          const kaTxt = ka.days_left <= 0 ? `保号已到期 ${Math.abs(ka.days_left)}天` : `保号剩 ${ka.days_left}天`;
          kaBadge = `<button type="button" onclick="openKeepaliveModal('${escapeJs(p.iccid)}', '${escapeJs(title)}', '${escapeJs(p.iccid_masked)}', '${escapeJs(p.phone || '')}')" class="px-1.5 py-0.5 rounded text-[10px] font-mono border ${kaCls}" title="到期日: ${escapeHtml(ka.due_date || '')}（点击修改）">📅 ${escapeHtml(kaTxt)}</button>`;
        }
        const phoneStr = String(p.phone || '').trim();
        const phoneBadge = phoneStr
          ? `<button onclick="copyToClipboard('${escapeJs(phoneStr)}', 'eSIM 号码')" class="inline-flex items-center gap-1 px-2 py-0.5 rounded-lg bg-emerald-500/15 hover:bg-emerald-500/25 text-emerald-300 border border-emerald-500/35 font-mono text-xs font-semibold transition" title="点击复制本机号码">📞 ${escapeHtml(phoneStr)} 📋</button>`
          : `<button onclick="promptEsimPhone('${escapeJs(p.iccid)}', '', '${escapeJs(title)}')" class="inline-flex items-center gap-1 px-2 py-0.5 rounded-lg bg-slate-800/80 hover:bg-slate-700 text-slate-400 hover:text-cyan-300 border border-slate-700/80 text-[11px] transition" title="手动补录或修正此卡本机号码">📞 未录入号码（点击补录）</button>`;
        const iccidTail = escapeHtml((p.iccid_masked || p.iccid || '').slice(-4) || '--');

        return `
          <div class="p-4 rounded-2xl border ${borderCls} flex flex-col justify-between gap-3 transition">
            <div class="space-y-1.5">
              <div class="flex flex-wrap items-center gap-2">
                <span class="text-base">${escapeHtml(reg.flag || '🌍')}</span>
                <span class="font-bold text-white text-sm">${escapeHtml(title)}</span>
                ${stateBadge}
                <span class="px-1.5 py-0.5 rounded text-[10px] font-mono bg-slate-800/90 text-cyan-300 border border-slate-700">${escapeHtml(reg.name || '')}</span>
                ${polBadge}
                ${kaBadge}
              </div>
              <div class="flex flex-wrap items-center gap-2">
                ${phoneBadge}
              </div>
              <div class="flex flex-wrap items-center gap-x-3 gap-y-0.5 text-[11px] text-slate-400">
                ${subTitle ? `<span>${escapeHtml(subTitle)}</span>` : ''}
                <button onclick="copyToClipboard('${escapeJs(p.iccid)}', 'eSIM ICCID')" class="font-mono text-slate-500 hover:text-cyan-300 underline decoration-dotted" title="点击复制完整 ICCID: ${escapeHtml(p.iccid_masked || '')}">
                  ICCID …${iccidTail} 📋
                </button>
              </div>
            </div>

            <div class="flex flex-wrap items-center gap-1.5 pt-2.5 border-t border-slate-800/70">
              ${isEn ? `
                ${res.slot !== res.active_data_slot ? `
                  <button onclick="openFlashSwitchModal(${res.slot})" class="px-2.5 py-1.5 rounded-xl bg-amber-500/20 hover:bg-amber-500/30 text-amber-300 border border-amber-500/40 font-bold transition" title="临时切往此卡收海外短信验证码，收到自动切回卡 1">
                    ⏱️ 闪切收码
                  </button>
                ` : ''}
                <button onclick="toggleEsimProfile('${escapeJs(p.iccid)}', '${escapeJs(p.isdp_aid || '')}', 'disable')" class="px-2.5 py-1.5 rounded-xl bg-slate-800 hover:bg-slate-700 text-slate-300 border border-slate-700 transition">
                  停用
                </button>
              ` : `
                <button onclick="toggleEsimProfile('${escapeJs(p.iccid)}', '${escapeJs(p.isdp_aid || '')}', 'enable')" class="px-3 py-1.5 rounded-xl bg-emerald-500 hover:bg-emerald-400 text-black font-bold transition">
                  🟢 启用此号
                </button>
              `}
              <button onclick="openCardInbox('${escapeJs(p.iccid_masked || title)}')" class="px-2.5 py-1.5 rounded-xl bg-slate-800 hover:bg-slate-700 text-sky-300 border border-slate-700 transition" title="查看该卡的融合短信会话">
                💬 看短信
              </button>
              <button onclick="openKeepaliveModal('${escapeJs(p.iccid)}', '${escapeJs(title)}', '${escapeJs(p.iccid_masked)}', '${escapeJs(p.phone || '')}')" class="px-2.5 py-1.5 rounded-xl bg-slate-800 hover:bg-slate-700 text-emerald-300 border border-slate-700 transition">
                📅 保号
              </button>
              ${ka ? `
                <button onclick="touchSimKeepalive('${escapeJs(p.iccid_masked)}', '${escapeJs(title)}')" class="px-2 py-1.5 rounded-xl bg-emerald-500/15 hover:bg-emerald-500/25 text-emerald-300 border border-emerald-500/30 transition" title="记录今日已完成保号活跃">
                  ✓ 打卡
                </button>
              ` : ''}
              <button onclick="promptEsimPhone('${escapeJs(p.iccid)}', '${escapeJs(p.phone || '')}', '${escapeJs(title)}')" class="px-2.5 py-1.5 rounded-xl bg-slate-800 hover:bg-slate-700 text-emerald-300 border border-slate-700 transition" title="手动录入或清除本机号码">
                📞 号码
              </button>
              <button onclick="promptEsimNickname('${escapeJs(p.iccid)}', '${escapeJs(p.nickname || '')}')" class="px-2.5 py-1.5 rounded-xl bg-slate-800 hover:bg-slate-700 text-cyan-300 border border-slate-700 transition">
                ✏️ 备注
              </button>
              <button onclick="confirmDeleteEsimProfile('${escapeJs(p.iccid)}', '${escapeJs(p.isdp_aid || '')}', '${escapeJs(title)}', ${isEn})" class="px-2.5 py-1.5 rounded-xl bg-rose-500/10 hover:bg-rose-500/20 text-rose-400 border border-rose-500/30 transition">
                🗑️ 删除
              </button>
            </div>
          </div>
        `;
      }).join('');
    }
  }

  const tabNotifBadge = document.getElementById('esim-tab-notif-badge');
  if (tabNotifBadge) {
    tabNotifBadge.classList.toggle('hidden', notifs.length <= 0);
    tabNotifBadge.innerText = String(notifs.length);
  }

  // 渲染通知队列
  const nBadge = document.getElementById('esim-notif-badge');
  if (nBadge) {
    nBadge.innerText = `${notifs.length} 条待处理`;
    nBadge.className = notifs.length > 0
      ? 'px-2 py-0.5 rounded-full text-[10px] font-mono bg-amber-500/20 text-amber-300 border border-amber-500/40 font-bold'
      : 'px-2 py-0.5 rounded-full text-[10px] font-mono bg-slate-800 text-slate-400 border border-slate-700';
  }
  const nList = document.getElementById('esim-notifs-list');
  if (nList) {
    if (!notifs.length) {
      nList.innerHTML = '<div class="text-slate-500 text-center py-2">当前芯片无积压通知回执</div>';
    } else {
      nList.innerHTML = notifs.map(n => {
        const seqNum = Number.isInteger(Number(n.seq)) ? Number(n.seq) : 0;
        const tail = String(n.iccid_masked || '').slice(-4);
        const mp = profiles.find(px => px.iccid_masked === n.iccid_masked || (tail && px.iccid_masked && px.iccid_masked.endsWith(tail)));
        const nLabel = n.card_label || (mp && (mp.nickname || mp.provider)) || '';
        const nPhone = n.phone || (mp && mp.phone) || '';
        const idTag = [nLabel, nPhone].filter(Boolean).join(' · ');
        return `
        <div class="p-2.5 rounded-xl bg-slate-900/80 border border-slate-800 flex flex-col sm:flex-row sm:items-center justify-between gap-2">
          <div class="font-mono text-[11px]">
            <span class="px-1.5 py-0.5 rounded bg-purple-500/20 text-purple-300 border border-purple-500/30 mr-1.5">#${seqNum} ${escapeHtml(n.operation)}</span>
            ${idTag ? `<span class="text-emerald-300 font-semibold mr-1.5">${escapeHtml(idTag)}</span>` : ''}
            <span class="text-slate-500">ICCID …${escapeHtml(tail || n.iccid_masked || '')}</span>
            <span class="text-slate-500 ml-1">→ ${escapeHtml(n.address || '')}</span>
          </div>
          <div class="flex items-center gap-1.5 self-end sm:self-auto">
            <button type="button" onclick="processEsimNotifications(${seqNum})" class="px-2 py-1 rounded-lg bg-cyan-600/20 hover:bg-cyan-600/30 text-cyan-300 border border-cyan-500/30 text-[11px]">上报</button>
            <button type="button" onclick="removeEsimNotifications(${seqNum})" class="px-2 py-1 rounded-lg bg-slate-800 hover:bg-rose-950 text-slate-400 hover:text-rose-300 border border-slate-700 text-[11px]">移除</button>
          </div>
        </div>
      `;
      }).join('');
    }
  }
}

function renderEsimDownloadBanner(dl) {
  const banner = document.getElementById('esim-dl-banner');
  if (!banner || !dl) return;
  const recentDone = !dl.running && dl.finished_at && (Date.now() / 1000 - dl.finished_at < 25);
  if (!dl.running && !recentDone) {
    banner.classList.add('hidden');
    return;
  }
  banner.classList.remove('hidden');
  const dot = document.getElementById('esim-dl-dot');
  const titleEl = document.getElementById('esim-dl-title');
  const msgEl = document.getElementById('esim-dl-msg');
  const apduEl = document.getElementById('esim-dl-apdu');
  const elapEl = document.getElementById('esim-dl-elapsed');
  const logsEl = document.getElementById('esim-dl-logs');

  if (dl.running) {
    banner.className = 'p-4 rounded-2xl bg-purple-950/40 border border-purple-500/40 space-y-2.5 text-xs';
    if (dot) dot.className = 'w-2.5 h-2.5 rounded-full bg-purple-400 animate-ping shrink-0';
    if (titleEl) titleEl.innerText = `⚡ 正在向 SIM ${dl.slot || 2} 下载写入 eSIM (${dl.smdp || ''})...`;
  } else if (dl.ok) {
    banner.className = 'p-4 rounded-2xl bg-emerald-950/35 border border-emerald-500/40 space-y-2.5 text-xs';
    if (dot) dot.className = 'w-2.5 h-2.5 rounded-full bg-emerald-400 shrink-0';
    if (titleEl) titleEl.innerText = '✅ eSIM 下载写入完成！';
  } else {
    banner.className = 'p-4 rounded-2xl bg-rose-950/35 border border-rose-500/40 space-y-2.5 text-xs';
    if (dot) dot.className = 'w-2.5 h-2.5 rounded-full bg-rose-400 shrink-0';
    if (titleEl) titleEl.innerText = '❌ eSIM 下载写入未成功';
  }
  if (msgEl) msgEl.innerText = dl.msg || dl.error || '';
  if (apduEl) apduEl.innerText = `${dl.apdu_count || 0} 帧 APDU`;
  if (elapEl) elapEl.innerText = `${dl.elapsed_s || 0}s`;
  if (logsEl && Array.isArray(dl.logs)) {
    logsEl.innerHTML = dl.logs.map(l => `<div>${escapeHtml(l)}</div>`).join('');
    logsEl.scrollTop = logsEl.scrollHeight;
  }
}

function _releaseEsimDownloadBtn() {
  const btn = document.getElementById('btn-esim-download');
  if (btn) {
    delete btn.dataset.keepBusy;
    btn.disabled = false;
    btn.classList.remove('opacity-60', 'cursor-not-allowed');
    btn.innerText = '⚡ 免读卡器立即下载并写入白卡';
  }
}

function startEsimDownloadPolling() {
  const btn = document.getElementById('btn-esim-download');
  if (btn) {
    btn.dataset.keepBusy = '1';
    btn.disabled = true;
    btn.innerText = '⏳ 正在向芯片分片写卡中，请勿拔卡...';
  }
  startManagedPoll('euicc_download', async () => {
    const res = await apiCall('euicc.download_status');
    if (!res || !res.ok || !res.download) return { error: true };
    const dl = res.download;
    renderEsimDownloadBanner(dl);
    if (!dl.running) {
      _releaseEsimDownloadBtn();
      if (dl.ok) {
        showToast(dl.msg || 'eSIM 写入成功！');
        clearEsimForm();
      } else {
        showToast('写卡失败: ' + (dl.error || dl.msg || ''), false);
      }
      loadEsimOverview(true);
      loadSimOverview(false);
      return { stop: true };
    }
    return { stop: false };
  }, 1500, {
    maxErrors: 15,
    errorToast: 'eSIM 写卡进度轮询连续失败，请点击刷新检查卡片写入结果',
    onMaxErrors: _releaseEsimDownloadBtn
  });
}

async function submitEsimDownload() {
  const slot = getSelectedEsimSlot();
  const activation_code = (document.getElementById('esim-lpa-input')?.value || '').trim();
  const smdp = (document.getElementById('esim-smdp-input')?.value || '').trim();
  const matching_id = (document.getElementById('esim-mid-input')?.value || '').trim();
  const nickname = (document.getElementById('esim-nick-input')?.value || '').trim();
  const confirmation_code = (document.getElementById('esim-cc-input')?.value || '').trim();
  const auto_enable = !!document.getElementById('esim-auto-enable')?.checked;
  const auto_notify = !!document.getElementById('esim-auto-notify')?.checked;
  const attach_imei = !!document.getElementById('esim-attach-imei')?.checked;

  if (!activation_code && !smdp) {
    return showToast('请先上传/粘贴 eSIM 二维码图片，或输入 LPA 激活码 / SM-DP+ 地址', false);
  }
  return withBusy('btn-esim-download', async () => {
    showToast(`正在校验激活码并启动 SIM ${slot} 在线写卡任务...`);
    const res = await apiCall('euicc.download', {
      slot,
      activation_code,
      smdp,
      matching_id,
      confirmation_code,
      nickname,
      auto_enable,
      auto_notify,
      attach_imei
    }, { timeout: 130000 });
    if (res && res.ok) {
      if (res.download) renderEsimDownloadBanner(res.download);
      startEsimDownloadPolling();
    } else {
      _releaseEsimDownloadBtn();
      showToast((res && res.error) || '启动写卡失败', false);
    }
  }, '⏳ 启动写卡...', 'euicc.download');
}

async function toggleEsimProfile(iccid, isdp_aid, action) {
  return withBusy(null, async () => {
    const slot = getSelectedEsimSlot();
    const auto_notify = document.getElementById('esim-auto-notify') ? document.getElementById('esim-auto-notify').checked : true;
    showToast(action === 'enable' ? '正在切换启用该 eSIM 号码（主卡不断流）...' : '正在停用该 eSIM 号码...');
    const res = await apiCall(action === 'enable' ? 'euicc.enable' : 'euicc.disable', {
      slot,
      iccid,
      isdp_aid,
      auto_notify
    }, { timeout: 90000 });
    if (res && res.ok) {
      const baseMsg = res.msg || '号码状态切换成功';
      showToast(res.vowifi_auto_started ? `${baseMsg}（已按卡策略自动拉起 VoWiFi）` : baseMsg);
      if (res.vowifi_auto_started) loadVowifiStatus(false, true);
      if (res.overview && res.overview.ok) {
        esimOverviewCache = res.overview;
        renderEsimOverview(res.overview);
      } else {
        loadEsimOverview(true);
      }
      loadSimOverview(false);
    } else {
      showToast('操作失败: ' + ((res && res.error) || ''), false);
    }
  }, action === 'enable' ? '启用中...' : '停用中...', 'euicc.toggle');
}

async function promptEsimNickname(iccid, curNick) {
  const slot = getSelectedEsimSlot();
  const next = prompt('请输入该 eSIM 号码的备注名称（支持中文与国旗 Emoji，留空则清除备注）：', curNick || '');
  if (next === null) return;
  showToast('正在保存号码备注...');
  const res = await apiCall('euicc.nickname', { slot, iccid, nickname: next.trim() });
  if (res && res.ok) {
    showToast(res.msg || '备注已保存');
    if (res.overview && res.overview.ok) {
      esimOverviewCache = res.overview;
      renderEsimOverview(res.overview);
    } else {
      loadEsimOverview(true);
    }
    loadSimOverview(false);
  } else {
    showToast('保存备注失败: ' + ((res && res.error) || ''), false);
  }
}

async function promptEsimPhone(iccid, curPhone, title) {
  const next = prompt(
    `为「${title || 'eSIM'}」录入/修改本机号码（留空则清除手动号码，恢复自动同步 VoWiFi 号码）：`,
    curPhone || '',
  );
  if (next === null) return;
  showToast('正在保存本机号码...');
  const res = await apiCall('euicc.set_phone', { iccid, phone: next.trim() });
  if (res && res.ok) {
    showToast(res.msg || '号码已保存');
    if (res.overview && res.overview.ok) {
      esimOverviewCache = res.overview;
      renderEsimOverview(res.overview);
    } else {
      loadEsimOverview(true);
    }
    loadSimOverview(false);
    loadVowifiMessages(false);
    if (typeof loadVowifiStatus === 'function') loadVowifiStatus(false);
  } else {
    showToast('保存号码失败: ' + ((res && res.error) || ''), false);
  }
}

async function confirmDeleteEsimProfile(iccid, isdp_aid, title, isEnabled) {
  const slot = getSelectedEsimSlot();
  const warn = `⚠️ 危险操作确认：\n\n确定要从白卡芯片永久删除【${title}】(${iccid}) 吗？\n` +
    (isEnabled ? '（该号码当前处于启用态，系统将先自动停用再删除）\n' : '') +
    '注意：部分一次性海外二维码删除后需在运营商后台重新申请补发！';
  if (!confirm(warn)) return;
  return withBusy(null, async () => {
    showToast('正在从芯片安全删除号码并向运营商同步释放回执...');
    const res = await apiCall('euicc.delete', { slot, iccid, isdp_aid, auto_notify: true }, { timeout: 90000 });
    if (res && res.ok) {
      showToast(res.msg || '已永久删除该 eSIM 号码');
      if (res.overview && res.overview.ok) {
        esimOverviewCache = res.overview;
        renderEsimOverview(res.overview);
      } else {
        loadEsimOverview(true);
      }
      loadSimOverview(false);
    } else {
      showToast('删除失败: ' + ((res && res.error) || ''), false);
    }
  }, '删除中...', 'euicc.delete');
}

async function processEsimNotifications(seq = 'all') {
  const slot = getSelectedEsimSlot();
  showToast('正在向运营商服务器同步并清理通知回执...');
  const res = await apiCall('euicc.notif_process', { slot, seq, remove_after: true });
  if (res && res.ok) {
    showToast(res.msg || '通知回执已处理完成');
    loadEsimOverview(true);
  } else {
    showToast('上报失败: ' + ((res && res.error) || ''), false);
  }
}

async function removeEsimNotifications(seq = 'all') {
  const slot = getSelectedEsimSlot();
  if (seq === 'all' && !confirm('确定直接清空芯片内所有未上报的通知记录吗？（仅移除本地记录，不会通知运营商）')) return;
  const res = await apiCall('euicc.notif_remove', { slot, seq });
  if (res && res.ok) {
    showToast(res.msg || '通知记录已清空');
    loadEsimOverview(true);
  } else {
    showToast('移除失败: ' + ((res && res.error) || ''), false);
  }
}

window.addEventListener('resize', () => requestAnimationFrame(renderTrafficChart));

// =========================================================================
// Phase 3: 用户态 VoWiFi (SWu IKEv2/EAP-AKA + IMS SMS-over-IP) 前端逻辑
// =========================================================================
let vowifiPresetsCache = [];
let vowifiConfigLoaded = false;
let vowifiCurrentSubtab = 'euicc';
let vowifiPoliciesCache = {};
let vowifiKeepaliveMap = {};
let vowifiInboxView = 'threads';
let vowifiActiveThreadId = '';
let vowifiInboxData = null;
let vowifiSearchTimer = null;
let vowifiLastStatusObj = {};
let vowifiLastConfigObj = {};

const ESIM_SUBTABS = ['euicc', 'inbox', 'vowifi', 'forward', 'install'];

function switchEsimSubtab(sub) {
  vowifiCurrentSubtab = ESIM_SUBTABS.includes(sub) ? sub : 'euicc';
  ESIM_SUBTABS.forEach(key => {
    const panel = document.getElementById(`esim-subpanel-${key}`);
    const btn = document.getElementById(`esim-subtab-btn-${key}`);
    if (panel) panel.classList.toggle('hidden', key !== vowifiCurrentSubtab);
    if (btn) btn.classList.toggle('subtab-active', key === vowifiCurrentSubtab);
  });

  if (vowifiCurrentSubtab === 'vowifi') {
    loadVowifiStatus(true);
  } else if (vowifiCurrentSubtab === 'inbox') {
    loadVowifiMessages(false);
    loadVowifiStatus(false, true);
  } else if (vowifiCurrentSubtab === 'forward') {
    loadCommPushConfig();
    if (!vowifiConfigLoaded) loadVowifiStatus(true, false);
  }
  syncVowifiPolling(String(vowifiLastStatusObj.state || 'stopped'));
}

function refreshEsimWorkspace() {
  loadEsimOverview(true);
  loadVowifiStatus(vowifiCurrentSubtab === 'vowifi', vowifiCurrentSubtab !== 'vowifi');
  loadCommPushConfig();
  loadVowifiMessages(vowifiCurrentSubtab === 'inbox');
}

function quickToggleVowifiFromHero() {
  const st = String(vowifiLastStatusObj.state || 'stopped');
  if (!st || st === 'stopped') {
    controlVowifiService('start');
  } else {
    controlVowifiService('stop');
  }
}

function copyHeroVowifiMsisdn() {
  const profList = (esimOverviewCache && Array.isArray(esimOverviewCache.profiles)) ? esimOverviewCache.profiles : [];
  const enabledProf = profList.find(p => p.enabled);
  const num = String(
    (vowifiLastStatusObj && vowifiLastStatusObj.msisdn)
    || (enabledProf && enabledProf.phone)
    || ''
  ).trim();
  if (num) copyToClipboard(num, 'VoWiFi 本机号码');
}

async function openCardInbox(cardKeyOrName) {
  switchTab('esim');
  switchEsimSubtab('inbox');
  await loadVowifiMessages(false);
  const cards = (vowifiInboxData && vowifiInboxData.cards) || [];
  const needle = String(cardKeyOrName || '').trim();
  const tail = needle.slice(-4);
  const hit = cards.find(c => (
    c.key === needle
    || c.iccid_masked === needle
    || c.label === needle
    || (tail && c.iccid_masked && c.iccid_masked.endsWith(tail))
  ));
  const cardSel = document.getElementById('vowifi-inbox-card');
  if (cardSel && hit) {
    cardSel.value = hit.key;
    await loadVowifiMessages(false);
  } else if (needle && !hit) {
    showToast('该卡片暂无独立短信记录，已为你展示全部收件箱');
  }
}

function stopVowifiPolling() {
  stopManagedPoll('vowifi_status');
  stopManagedPoll('vowifi_inbox');
}

function isVowifiVisible() {
  const pEsim = document.getElementById('panel-esim');
  const pVo = document.getElementById('esim-subpanel-vowifi');
  return Boolean(pEsim && !pEsim.classList.contains('hidden') && pVo && !pVo.classList.contains('hidden'));
}

function isVowifiInboxVisible() {
  const pEsim = document.getElementById('panel-esim');
  const pIn = document.getElementById('esim-subpanel-inbox');
  return Boolean(pEsim && !pEsim.classList.contains('hidden') && pIn && !pIn.classList.contains('hidden'));
}

function syncVowifiPolling(stateStr) {
  const activeStates = new Set(['starting', 'waiting_sim', 'suspended_sim_active', 'entitlement_check', 'probing', 'ike_connecting', 'ims_registering', 'registered', 'backoff_wait']);
  if (isVowifiVisible() && activeStates.has(stateStr)) {
    startManagedPoll('vowifi_status', async () => {
      if (!isVowifiVisible()) return { stop: true };
      await loadVowifiStatus(false, true);
      return { stop: false };
    }, 4000, { maxErrors: 12 });
  } else {
    stopManagedPoll('vowifi_status');
  }

  if (isVowifiInboxVisible() && stateStr === 'registered') {
    startManagedPoll('vowifi_inbox', async () => {
      if (!isVowifiInboxVisible()) return { stop: true };
      await loadVowifiMessages(false);
      return { stop: false };
    }, 6000, { maxErrors: 12 });
  } else {
    stopManagedPoll('vowifi_inbox');
  }
}

async function loadVowifiStatus(forceFormSync = false, skipFormFill = false) {
  const res = await apiCall('vowifi.status', {});
  if (!res || !res.ok) return;
  renderVowifiStatus(res, forceFormSync || !vowifiConfigLoaded, skipFormFill);
}

function renderVowifiStatus(res, fillForm = false, skipFormFill = false) {
  const st = res.status || {};
  const cfg = res.config || {};
  vowifiLastStatusObj = st;
  vowifiLastConfigObj = cfg;
  const presets = Array.isArray(res.presets) ? res.presets : [];
  if (presets.length) vowifiPresetsCache = presets;

  const badge = document.getElementById('vowifi-tab-badge');
  const pill = document.getElementById('vowifi-state-pill');
  const state = String(st.state || 'stopped');
  const label = st.state_label || state;

  let badgeCls = 'bg-slate-800 text-slate-400 border-slate-700';
  let badgeText = '未启动';
  if (state === 'registered') {
    badgeCls = 'bg-emerald-500/20 text-emerald-300 border-emerald-500/40';
    badgeText = '已在线';
  } else if (state !== 'stopped') {
    badgeCls = 'bg-amber-500/20 text-amber-300 border-amber-500/40';
    badgeText = state === 'waiting_sim' ? '待写卡' : '连接中';
  }
  if (badge) {
    badge.className = `px-1.5 py-0.5 rounded-full text-[10px] font-mono border ${badgeCls}`;
    badge.textContent = badgeText;
  }
  if (pill) {
    pill.className = `px-2.5 py-0.5 rounded-full text-[11px] font-mono border ${badgeCls}`;
    pill.textContent = st.engine === 'ims-go' ? `${label} · ims-go` : label;
  }

  const heroVoPill = document.getElementById('esim-hero-vowifi-pill');
  if (heroVoPill) {
    heroVoPill.className = `px-2 py-0.5 rounded-lg border font-mono transition ${badgeCls}`;
    heroVoPill.textContent = `📶 VoWiFi: ${badgeText}`;
  }
  const heroToggleBtn = document.getElementById('esim-hero-vowifi-toggle');
  if (heroToggleBtn) {
    if (state === 'stopped' || !state) {
      heroToggleBtn.textContent = '▶️ 启动 VoWiFi';
      heroToggleBtn.className = 'px-3 py-1.5 rounded-xl bg-emerald-600/20 hover:bg-emerald-600/35 text-emerald-300 border border-emerald-500/35 text-xs font-semibold transition';
    } else {
      heroToggleBtn.textContent = '⏹️ 停止 VoWiFi';
      heroToggleBtn.className = 'px-3 py-1.5 rounded-xl bg-rose-600/20 hover:bg-rose-600/35 text-rose-300 border border-rose-500/35 text-xs font-semibold transition';
    }
  }
  const heroMsisdnBtn = document.getElementById('esim-hero-msisdn');
  if (heroMsisdnBtn) {
    const profList = (esimOverviewCache && Array.isArray(esimOverviewCache.profiles)) ? esimOverviewCache.profiles : [];
    const enabledProf = profList.find(p => p.enabled);
    const displayNum = String(st.msisdn || (enabledProf && enabledProf.phone) || '').trim();
    if (displayNum) {
      heroMsisdnBtn.textContent = `📞 ${displayNum}`;
      heroMsisdnBtn.classList.remove('hidden');
    } else {
      heroMsisdnBtn.classList.add('hidden');
    }
  }
  const sendHintEl = document.getElementById('vowifi-inbox-send-hint');
  if (sendHintEl) {
    sendHintEl.textContent = state === 'registered'
      ? `✅ VoWiFi IMS 已注册 (${st.msisdn || st.carrier || 'ready'})，底部可直接回复短信或发保号短信。`
      : '提示：VoWiFi 当前未注册，若需外发请先前往「VoWiFi 隧道」启动服务；收到新验证码时将自动出现在上方。';
  }

  const presetObj = vowifiPresetsCache.find(p => p.id === (cfg.preset || st.preset)) || vowifiPresetsCache[0];
  const carrierBadge = document.getElementById('vowifi-carrier-badge');
  if (carrierBadge && presetObj) {
    carrierBadge.textContent = `${presetObj.flag || ''} ${presetObj.name}`;
  }

  const innerEl = document.getElementById('vowifi-inner-ip');
  if (innerEl) innerEl.textContent = st.inner_ip4 || st.inner_ip6 || '--';
  const routeEl = document.getElementById('vowifi-route-label');
  if (routeEl) routeEl.textContent = `路由模式: ${st.route_mode || cfg.route_mode || 'auto'}`;

  const epdgEl = document.getElementById('vowifi-epdg-endpoint');
  if (epdgEl) epdgEl.textContent = st.epdg_ip ? `${st.epdg_ip}:${st.epdg_port || 4500}` : '--';
  const epdgSub = document.getElementById('vowifi-epdg-host-sub');
  if (epdgSub) epdgSub.textContent = st.epdg_host || cfg.epdg_host || '--';

  const pcscfEl = document.getElementById('vowifi-pcscf-ip');
  if (pcscfEl) pcscfEl.textContent = st.pcscf_ip || '--';
  const regSub = document.getElementById('vowifi-reg-sub');
  if (regSub) regSub.textContent = st.registered ? 'IMS 已注册 (SMS-over-IP 就绪)' : '未注册';

  const msisdnEl = document.getElementById('vowifi-msisdn');
  if (msisdnEl) msisdnEl.textContent = st.msisdn || '--';
  const updEl = document.getElementById('vowifi-updated-at');
  if (updEl) updEl.textContent = st.updated_at ? `更新: ${st.updated_at}` : '--';

  const autostartChk = document.getElementById('vowifi-autostart-chk');
  if (autostartChk) autostartChk.checked = Boolean(res.service_enabled);

  const errBanner = document.getElementById('vowifi-error-banner');
  if (errBanner) {
    if (st.last_error) {
      errBanner.classList.remove('hidden');
      errBanner.textContent = `提示: ${st.last_error}`;
    } else {
      errBanner.classList.add('hidden');
      errBanner.textContent = '';
    }
  }

  // Env chips & ims-go readiness
  const ig = (res.env && res.env.ims_go) || {};
  const envEl = document.getElementById('vowifi-env-chips');
  if (envEl && res.env) {
    const lcOk = Boolean(res.env.libcrypto && res.env.libcrypto.ok);
    const chips = [
      ['libcrypto', lcOk],
      ['/dev/net/tun', Boolean(res.env.tun_available)],
      ['XFRM', Boolean(res.env.xfrm_available)],
    ];
    let htmlChips = chips.map(([name, ok]) => (
      `<span class="px-2 py-0.5 rounded-md text-[10px] font-mono border ${ok ? 'bg-emerald-500/15 text-emerald-300 border-emerald-500/30' : 'bg-rose-500/15 text-rose-300 border-rose-500/30'}">${escapeHtml(name)} ${ok ? '✓' : '✗'}</span>`
    )).join('');
    const igLabel = ig.available ? `ims-go v${ig.version || '0.1'} ✓` : 'ims-go 未安装';
    const igCls = ig.available
      ? 'bg-emerald-500/15 text-emerald-300 border-emerald-500/30'
      : 'bg-slate-800 text-slate-400 border-slate-700';
    htmlChips += `<span class="px-2 py-0.5 rounded-md text-[10px] font-mono border ${igCls}" title="${escapeHtml(ig.path || '')}">${escapeHtml(igLabel)}</span>`;
    envEl.innerHTML = htmlChips;
  }

  const igHint = document.getElementById('vowifi-imsgo-hint');
  if (igHint) {
    const curEng = String(st.engine || cfg.engine || 'python');
    if (!ig.available) {
      igHint.textContent = '⚠️ 未检测到外置 /opt/mu300/bin/mu300-ims-go 二进制；当前可正常使用 Python 轻量引擎，或部署后切换。';
    } else if (curEng === 'ims-go' && state === 'registered') {
      igHint.textContent = `✅ 当前正以 ims-go v${ig.version || '0.1'}（${ig.ims_go_version || 'gVisor'}）运行并注册成功，可直接执行下方 USSI / TS.43 / 通话信令操作（实时音频流规划于 P3-2b）。`;
    } else if (curEng === 'ims-go') {
      igHint.textContent = `引擎已配置为 ims-go v${ig.version || '0.1'}，当前隧道状态为「${badgeText}」，启动并注册后可使用下方 USSI / TS.43 / 通话信令功能。`;
    } else {
      igHint.textContent = `外置 ims-go v${ig.version || '0.1'}（${ig.size_mb || '--'} MB · GPL-3.0 独立子进程）已安装就绪；日常纯短信建议保持 Python 轻量引擎，需 USSI / TS.43 / 通话信令时请在左侧切为 ims-go 并重启隧道。`;
    }
  }
  const ts43Badge = document.getElementById('vowifi-ts43-files-badge');
  if (ts43Badge) {
    ts43Badge.textContent = `ims.json: ${ig.has_ims_json ? '✓' : '✗'} · wfc.json: ${ig.has_wfc_json ? '✓' : '✗'}`;
  }
  const callStEl = document.getElementById('vowifi-call-state');
  if (callStEl) {
    const ac = st.active_call;
    if (ac && ac.state) {
      const peer = ac.from || ac.to || '对方';
      callStEl.textContent = `${ac.direction === 'incoming' ? '来电' : '去电'} ${peer} · ${ac.state}`;
      callStEl.className = 'px-2 py-0.5 rounded text-[10px] font-mono bg-amber-500/20 text-amber-300 border border-amber-500/40 font-bold';
    } else {
      callStEl.textContent = '当前无活动通话';
      callStEl.className = 'px-2 py-0.5 rounded text-[10px] font-mono bg-slate-800 text-slate-400 border border-slate-700';
    }
  }
  if (st.entitlement) {
    renderVowifiEntitlementResult(st.entitlement);
  }

  // Diagnostic logs
  const logEl = document.getElementById('vowifi-events-log');
  if (logEl) {
    const evs = Array.isArray(st.events) ? st.events : [];
    if (!evs.length) {
      logEl.innerHTML = '<div class="text-slate-500">尚未启动 VoWiFi 守护进程</div>';
    } else {
      logEl.innerHTML = evs.map(ev => {
        const cls = ev.level === 'error' ? 'text-rose-300' : (ev.level === 'warn' ? 'text-amber-300' : 'text-slate-300');
        return `<div class="${cls}">[${escapeHtml((ev.time || '').slice(11) || '--')}] ${escapeHtml(ev.msg || '')}</div>`;
      }).join('');
    }
  }

  // Render probe state if present
  if (res.probe) {
    renderVowifiProbeState(res.probe);
  }

  // Populate preset dropdown & form fields on initial load or explicit refresh
  if (fillForm && !skipFormFill) {
    vowifiConfigLoaded = true;
    const sel = document.getElementById('vowifi-preset-select');
    if (sel && vowifiPresetsCache.length) {
      sel.innerHTML = vowifiPresetsCache.map(p => (
        `<option value="${escapeHtml(p.id)}">${escapeHtml(`${p.flag || '🌐'} ${p.name}${p.mcc ? ` (${p.mcc}${p.mnc})` : ''}${p.external ? ' [外部]' : ''}`)}</option>`
      )).join('');
      sel.value = cfg.preset || 'vodafone_nl';
    }
    const notesEl = document.getElementById('vowifi-preset-notes');
    if (notesEl && presetObj) notesEl.textContent = presetObj.notes || '';

    const setVal = (id, v) => { const el = document.getElementById(id); if (el) el.value = v ?? ''; };
    const setChk = (id, v) => { const el = document.getElementById(id); if (el) el.checked = Boolean(v); };

    setVal('vowifi-engine-select', cfg.engine || 'python');
    setVal('vowifi-route-mode', cfg.route_mode || 'auto');
    setVal('vowifi-socks5-host', cfg.socks5_host || '');
    setVal('vowifi-socks5-port', cfg.socks5_port || 1080);
    setVal('vowifi-socks5-user', cfg.socks5_user || '');
    const passEl = document.getElementById('vowifi-socks5-pass');
    if (passEl) {
      passEl.value = '';
      passEl.placeholder = cfg.socks5_pass_set ? '已保存（留空保持不变）' : '输入新密码或留空';
    }
    setChk('vowifi-clear-socks5-pass', false);
    setVal('vowifi-slot', String(cfg.slot || 2));
    setVal('vowifi-dh-group', String(cfg.dh_group || 14));
    setVal('vowifi-epdg-host', cfg.epdg_host || '');
    setVal('vowifi-ims-domain', cfg.ims_domain || '');
    setVal('vowifi-apn', cfg.apn || 'ims');
    setVal('vowifi-epdg-port', cfg.epdg_port || 500);
    setVal('vowifi-ip-family', cfg.ip_family || 'ipv4');
    setVal('vowifi-ipsec-3gpp', cfg.ipsec_3gpp || 'auto');
    setVal('vowifi-sip-transport', cfg.sip_transport || 'udp');
    setVal('vowifi-reject-code', String(cfg.reject_code || 486));
    setVal('vowifi-nat-keepalive', cfg.nat_keepalive || 25);
    setVal('vowifi-dpd-interval', cfg.dpd_interval || 120);
    setVal('vowifi-reg-expires', cfg.reg_expires || 3600);
    setVal('vowifi-smsc', cfg.smsc || '');
    setChk('vowifi-force-natt', cfg.force_natt !== false);
    setChk('vowifi-subscribe-reg', cfg.subscribe_reg !== false);
    setChk('vowifi-push-sms', cfg.push_sms !== false);
    setChk('vowifi-push-calls', cfg.push_calls !== false);
    setChk('fwd-vowifi-push-sms', cfg.push_sms !== false);
    setChk('fwd-vowifi-push-calls', cfg.push_calls !== false);
    setChk('vowifi-reject-calls', cfg.reject_calls !== false);
    setChk('vowifi-auto-start-on-switch', cfg.auto_start_on_switch === true);
    onVowifiRouteModeChange();
  }
  vowifiPoliciesCache = (cfg && cfg.card_policies && typeof cfg.card_policies === 'object') ? cfg.card_policies : {};
  renderVowifiCardPolicies(vowifiPoliciesCache);

  syncVowifiPolling(state);
}

function renderVowifiCardPolicies(policies) {
  const box = document.getElementById('vowifi-card-policies-box');
  if (!box) return;
  const entries = Object.entries(policies || {});
  if (!entries.length) {
    box.innerHTML = '<div class="text-[11px] text-slate-500">尚未保存单卡专属 VoWiFi 策略（切号频繁时建议点击右侧「存为当前卡专属策略」）</div>';
    return;
  }
  box.innerHTML = `
    <div class="text-[11px] text-slate-400">已绑定专属策略的卡片：</div>
    <div class="flex flex-wrap gap-1.5">
      ${entries.map(([key, pol]) => {
        const lbl = (pol && pol.label) || key;
        const phPart = (pol && pol.phone) ? ` · ${pol.phone}` : '';
        const autoTag = pol && pol.auto_start_on_switch ? ' · 自启' : '';
        return `
          <span class="inline-flex items-center gap-1.5 px-2 py-0.5 rounded-lg bg-slate-900 border border-slate-700 text-[11px] font-mono text-slate-200">
            <span>${escapeHtml(lbl)}${escapeHtml(phPart)} (${escapeHtml((pol && pol.preset) || '')}/${escapeHtml((pol && pol.route_mode) || '')}${autoTag})</span>
            <button onclick="deleteVowifiPolicy('${escapeJs(key)}')" class="text-rose-400 hover:text-rose-300" title="删除此专属策略">×</button>
          </span>
        `;
      }).join('')}
    </div>
  `;
}

function onVowifiPresetChange() {
  const sel = document.getElementById('vowifi-preset-select');
  if (!sel) return;
  const pid = sel.value;
  const p = vowifiPresetsCache.find(x => x.id === pid);
  const notesEl = document.getElementById('vowifi-preset-notes');
  if (notesEl) notesEl.textContent = (p && p.notes) ? p.notes : '';
  if (p && pid !== 'auto' && pid !== 'custom') {
    const setVal = (id, v) => { const el = document.getElementById(id); if (el) el.value = v ?? ''; };
    setVal('vowifi-epdg-host', p.epdg_host || '');
    setVal('vowifi-ims-domain', p.ims_domain || '');
    setVal('vowifi-apn', p.apn || 'ims');
    setVal('vowifi-dh-group', String(p.dh_group || 14));
    setVal('vowifi-epdg-port', p.epdg_port || 500);
    setVal('vowifi-ip-family', p.ip_family || 'ipv4');
    setVal('vowifi-ipsec-3gpp', p.ipsec_3gpp || 'auto');
    setVal('vowifi-sip-transport', p.sip_transport || 'udp');
  }
}

function onVowifiRouteModeChange() {
  const rm = (document.getElementById('vowifi-route-mode') || {}).value || 'auto';
  const box = document.getElementById('vowifi-socks5-box');
  if (box) box.classList.toggle('hidden', rm !== 'socks5' && rm !== 'auto');
}

function collectVowifiFormPayload() {
  const val = (id, d = '') => { const el = document.getElementById(id); return el ? el.value : d; };
  const chk = (id, d = false) => { const el = document.getElementById(id); return el ? Boolean(el.checked) : d; };
  const payload = {
    engine: val('vowifi-engine-select', 'python'),
    preset: val('vowifi-preset-select', 'vodafone_nl'),
    route_mode: val('vowifi-route-mode', 'auto'),
    socks5_host: val('vowifi-socks5-host', '').trim(),
    socks5_port: parseInt(val('vowifi-socks5-port', '1080'), 10) || 1080,
    socks5_user: val('vowifi-socks5-user', '').trim(),
    clear_socks5_pass: chk('vowifi-clear-socks5-pass', false),
    slot: parseInt(val('vowifi-slot', '2'), 10) || 2,
    dh_group: parseInt(val('vowifi-dh-group', '14'), 10) || 14,
    epdg_host: val('vowifi-epdg-host', '').trim(),
    ims_domain: val('vowifi-ims-domain', '').trim(),
    apn: val('vowifi-apn', 'ims').trim(),
    epdg_port: parseInt(val('vowifi-epdg-port', '500'), 10) || 500,
    ip_family: val('vowifi-ip-family', 'ipv4'),
    ipsec_3gpp: val('vowifi-ipsec-3gpp', 'auto'),
    sip_transport: val('vowifi-sip-transport', 'udp'),
    reject_code: parseInt(val('vowifi-reject-code', '486'), 10) || 486,
    nat_keepalive: parseInt(val('vowifi-nat-keepalive', '25'), 10) || 25,
    dpd_interval: parseInt(val('vowifi-dpd-interval', '120'), 10) || 120,
    reg_expires: parseInt(val('vowifi-reg-expires', '3600'), 10) || 3600,
    smsc: val('vowifi-smsc', '').trim(),
    force_natt: chk('vowifi-force-natt', true),
    subscribe_reg: chk('vowifi-subscribe-reg', true),
    push_sms: chk('vowifi-push-sms', true),
    push_calls: chk('vowifi-push-calls', true),
    reject_calls: chk('vowifi-reject-calls', true),
    auto_start_on_switch: chk('vowifi-auto-start-on-switch', false),
    autostart: chk('vowifi-autostart-chk', false),
  };
  const pwd = val('vowifi-socks5-pass', '');
  if (pwd) payload.socks5_pass = pwd;
  return payload;
}

async function saveCurrentVowifiPolicy() {
  const cfgPayload = collectVowifiFormPayload();
  const res = await apiCall('vowifi.policy_save', { slot: cfgPayload.slot || 2, config: cfgPayload });
  if (res && res.ok) {
    showToast(res.msg || '已存为当前卡专属策略');
    renderVowifiStatus(res, true, false);
    if (esimOverviewCache && esimOverviewCache.ok) renderEsimOverview(esimOverviewCache);
  } else {
    showToast((res && res.error) || '保存专属策略失败', false);
  }
}

async function deleteVowifiPolicy(key) {
  if (!confirm(`确定移除卡片策略 ${key} 吗？`)) return;
  const res = await apiCall('vowifi.policy_delete', { key });
  if (res && res.ok) {
    showToast(res.msg || '已删除卡片策略');
    renderVowifiStatus(res, false, true);
    if (esimOverviewCache && esimOverviewCache.ok) renderEsimOverview(esimOverviewCache);
  } else {
    showToast((res && res.error) || '移除策略失败', false);
  }
}

async function saveVowifiConfig() {
  showToast('正在保存 VoWiFi 配置...');
  const res = await apiCall('vowifi.config_set', collectVowifiFormPayload());
  if (res && res.ok) {
    showToast(res.msg || 'VoWiFi 配置已保存');
    renderVowifiStatus(res, true, false);
  } else {
    showToast('保存失败: ' + ((res && res.error) || ''), false);
  }
}

async function controlVowifiService(action) {
  return withBusy(null, async () => {
    const actMap = { start: '启动隧道', stop: '停止隧道', restart: '重启隧道', reregister: '重连注册' };
    showToast(`正在${actMap[action] || action}...`);
    if (action === 'start') {
      await apiCall('vowifi.config_set', collectVowifiFormPayload());
    }
    const res = await apiCall(`vowifi.${action}`, {});
    if (res && res.ok) {
      showToast(res.msg || '操作成功');
      if (res.status) renderVowifiStatus(res, false, true);
      else loadVowifiStatus(false, true);
    } else {
      showToast('操作失败: ' + ((res && res.error) || ''), false);
    }
  }, '', 'vowifi.service');
}

function renderVowifiEntitlementResult(ent) {
  const outEl = document.getElementById('vowifi-ts43-output');
  if (!outEl || !ent) return;
  outEl.classList.remove('hidden');
  const wsUrl = String(ent.websheet_url || '').trim();
  const safeWs = wsUrl.startsWith('https://') ? wsUrl : '';
  const statusTxt = ent.entitled ? '✅ 已授权激活 (entitled)' : (ent.pending ? '⏳ 等待确认 (pending)' : `⚠️ 操作: ${ent.action || 'unknown'}`);
  outEl.innerHTML = `
    <div class="text-emerald-300 font-semibold">${escapeHtml(statusTxt)}${ent.scheme ? ` · 协议: ${escapeHtml(ent.scheme)}` : ''}</div>
    ${ent.carrier ? `<div>运营商: ${escapeHtml(ent.carrier)}${ent.msisdn ? ` · 号码: ${escapeHtml(ent.msisdn)}` : ''}</div>` : ''}
    ${ent.detail ? `<div class="text-amber-300">说明: ${escapeHtml(ent.detail)}</div>` : ''}
    ${safeWs ? `<div>认证页面: <a href="${escapeHtml(safeWs)}" target="_blank" rel="noopener noreferrer" class="text-cyan-300 underline break-all">${escapeHtml(safeWs)}</a></div>` : ''}
  `;
}

async function sendVowifiUssd(action) {
  const inputEl = document.getElementById('vowifi-ussd-code');
  const outEl = document.getElementById('vowifi-ussd-output');
  const code = inputEl ? inputEl.value.trim() : '';
  if (action !== 'close' && !code) {
    showToast('请先输入 USSI 指令或回复内容', false);
    return;
  }
  return withBusy(null, async () => {
    showToast('正在执行 USSI 交互...');
    const res = await apiCall('vowifi.ussd', { action, code }, { timeout: 65000 });
    if (outEl) {
      outEl.classList.remove('hidden');
      if (res && res.ok) {
        outEl.textContent = `${res.message || '完成'}\n[状态: ${res.closed ? '会话已结束' : '等待继续回复'}${res.error_code ? ` · code=${res.error_code}` : ''}]`;
      } else {
        outEl.textContent = `错误: ${(res && res.error) || 'USSI 执行失败'}`;
      }
    }
    showToast((res && res.ok) ? 'USSI 响应已返回' : ((res && res.error) || 'USSI 执行失败'), Boolean(res && res.ok));
  }, '执行中...', 'vowifi.ussd');
}

async function checkVowifiEntitlement() {
  showToast('正在检查 GSMA TS.43 / WFC 开通资格...');
  const res = await apiCall('vowifi.entitlement', {});
  if (res && res.ok) {
    renderVowifiEntitlementResult(res);
    showToast(res.entitled ? 'WFC 资格检查通过' : '已获取 WFC 资格检查结果');
    loadVowifiStatus(false, true);
  } else {
    const outEl = document.getElementById('vowifi-ts43-output');
    if (outEl) {
      outEl.classList.remove('hidden');
      outEl.innerHTML = `<div class="text-amber-300">${escapeHtml((res && res.error) || 'TS.43 检查失败')}</div>`;
    }
    showToast((res && res.error) || 'TS.43 检查失败', false);
  }
}

async function controlVowifiCall(action) {
  const to = (document.getElementById('vowifi-call-to') || {}).value || '';
  const digits = (document.getElementById('vowifi-call-dtmf') || {}).value || '';
  if (action === 'dial' && !to.trim()) {
    showToast('请先输入被叫号码', false);
    return;
  }
  if (action === 'dtmf' && !digits.trim()) {
    showToast('请先输入 DTMF 按键', false);
    return;
  }
  return withBusy(null, async () => {
    const res = await apiCall('vowifi.call', { action, to: to.trim(), digits: digits.trim() });
    showToast((res && res.ok) ? (res.msg || '通话指令已执行') : ((res && res.error) || '通话指令失败'), Boolean(res && res.ok));
    loadVowifiStatus(false, true);
  }, '', 'vowifi.call');
}

async function runVowifiSimCheck() {
  const box = document.getElementById('vowifi-simcheck-box');
  const slot = parseInt((document.getElementById('vowifi-slot') || {}).value || '2', 10) || 2;
  if (box) {
    box.classList.remove('hidden');
    box.innerHTML = '<div class="text-cyan-300">正在通过独立 AT 通道探测副卡 USIM / ISIM，SIM 1 全程不断网...</div>';
  }
  const res = await apiCall('vowifi.sim_check', { slot });
  if (!box) return;
  if (!res || !res.ok) {
    box.innerHTML = `<div class="text-rose-300">探测失败: ${escapeHtml((res && res.error) || (res && res.reason) || '未知错误')}</div>`;
    return;
  }
  const readyBadge = res.ready_for_vowifi
    ? '<span class="px-2 py-0.5 rounded bg-emerald-500/20 text-emerald-300 border border-emerald-500/30">就绪</span>'
    : '<span class="px-2 py-0.5 rounded bg-amber-500/20 text-amber-300 border border-amber-500/30">未就绪</span>';
  const goWriteBtn = res.blank_seed
    ? `<button onclick="switchEsimSubtab('install')" class="mt-2 px-3 py-1 rounded-lg bg-purple-600/30 hover:bg-purple-600/40 text-purple-200 border border-purple-500/40 font-sans font-semibold transition">前往「写卡与回执」写入号码 →</button>`
    : '';
  box.innerHTML = `
    <div class="flex items-center justify-between gap-2 pb-1.5 border-b border-slate-800">
      <span class="text-white font-semibold">SIM ${escapeHtml(res.slot)} 探测结果 (当前上网主卡: SIM ${escapeHtml(res.active_data_slot)})</span>
      ${readyBadge}
    </div>
    <div class="text-slate-300">ICCID: ${escapeHtml(res.iccid_masked || '--')} · IMSI: ${escapeHtml(res.imsi_masked || '--')} · PLMN: ${escapeHtml((res.mcc && res.mnc) ? `${res.mcc}-${res.mnc}` : '--')}</div>
    <div class="text-slate-400">USIM AID: ${escapeHtml(res.usim_aid || '--')} · ISIM AID: ${escapeHtml(res.isim_aid || '无 (按 USIM 推导)')}</div>
    ${res.epdg_fqdn ? `<div class="text-cyan-300">推导 ePDG: ${escapeHtml(res.epdg_fqdn)} · IMS 域: ${escapeHtml(res.ims_domain || '--')}</div>` : ''}
    <div class="text-amber-200 font-sans pt-1">${escapeHtml(res.reason || '')}</div>
    ${goWriteBtn}
  `;
}

async function runVowifiProbe() {
  return withBusy(null, async () => {
    const epdgHost = (document.getElementById('vowifi-epdg-host') || {}).value || '';
    const preset = (document.getElementById('vowifi-preset-select') || {}).value || 'vodafone_nl';
    const dhGroup = parseInt((document.getElementById('vowifi-dh-group') || {}).value || '14', 10) || 14;
    const port = parseInt((document.getElementById('vowifi-epdg-port') || {}).value || '500', 10) || 500;
    const ipFamily = (document.getElementById('vowifi-ip-family') || {}).value || 'ipv4';
    const box = document.getElementById('vowifi-probe-box');
    if (box) {
      box.classList.remove('hidden');
      box.innerHTML = '<div class="p-3 rounded-xl bg-slate-900/80 border border-purple-500/30 text-purple-200">📡 正在向 ePDG 发送 IKE_SA_INIT 探活矩阵（default / direct / socks5 × 500/4500）...</div>';
    }
    const socksHost = (document.getElementById('vowifi-socks5-host') || {}).value || '';
    if (socksHost.trim()) {
      await apiCall('vowifi.config_set', collectVowifiFormPayload());
    }
    const res = await apiCall('vowifi.probe', {
      preset,
      host: epdgHost.trim(),
      ports: port === 4500 ? [4500] : [port, 4500],
      dh_group: dhGroup,
      ip_family: ipFamily,
      timeout: 2.5,
    }, { timeout: 115000 });
    if (!res || !res.ok) {
      if (box) box.innerHTML = `<div class="p-3 rounded-xl bg-rose-950/50 border border-rose-500/30 text-rose-300">探活启动失败: ${escapeHtml((res && res.error) || '')}</div>`;
      return;
    }
    stopManagedPoll('vowifi_probe');
    startManagedPoll('vowifi_probe', pollVowifiProbe, 900, {
      maxErrors: 12,
      errorToast: 'ePDG 探活状态轮询连续失败，已停止自动刷新',
      onMaxErrors: () => {
        if (box) box.innerHTML = '<div class="p-3 rounded-xl bg-rose-950/50 border border-rose-500/30 text-rose-300">探活状态查询超时，请稍后重新执行探活</div>';
      }
    });
  }, '探活中...', 'vowifi.probe');
}

async function pollVowifiProbe() {
  const res = await apiCall('vowifi.probe_status', {});
  if (!res || !res.ok || !res.probe) return { error: true };
  renderVowifiProbeState(res.probe);
  if (!res.probe.running) {
    return { stop: true };
  }
  return { stop: false };
}

function renderVowifiProbeState(probe) {
  const box = document.getElementById('vowifi-probe-box');
  if (!box) return;
  if (probe.running) {
    box.classList.remove('hidden');
    box.innerHTML = '<div class="p-3 rounded-xl bg-slate-900/80 border border-purple-500/30 text-purple-200">📡 ePDG 探活进行中，请稍候...</div>';
    return;
  }
  if (probe.error) {
    box.classList.remove('hidden');
    box.innerHTML = `<div class="p-3 rounded-xl bg-rose-950/50 border border-rose-500/30 text-rose-300">探活异常: ${escapeHtml(probe.error)}</div>`;
    return;
  }
  const r = probe.result;
  if (!r || !Array.isArray(r.results)) return;
  box.classList.remove('hidden');
  const rows = r.results.map(item => {
    const stCls = item.ok ? 'text-emerald-300' : (item.status === 'timeout' ? 'text-amber-300' : 'text-rose-300');
    return `
      <tr class="border-t border-slate-800/80">
        <td class="py-1.5 pr-2 font-mono text-white">${escapeHtml(item.route_mode)}</td>
        <td class="py-1.5 pr-2 font-mono text-slate-300">:${escapeHtml(item.port)}</td>
        <td class="py-1.5 pr-2 font-mono text-slate-400">${escapeHtml(item.resolved_ip || '--')}</td>
        <td class="py-1.5 pr-2 font-mono ${stCls}">${escapeHtml(item.status)}</td>
        <td class="py-1.5 pr-2 font-mono text-slate-300">${item.rtt_ms !== null && item.rtt_ms !== undefined ? `${escapeHtml(item.rtt_ms)}ms` : '--'}</td>
        <td class="py-1.5 text-slate-400">${escapeHtml(item.detail || '')}</td>
      </tr>
    `;
  }).join('');
  const sumCls = r.any_replied ? 'bg-emerald-950/40 border-emerald-500/30 text-emerald-200' : 'bg-amber-950/40 border-amber-500/30 text-amber-200';
  box.innerHTML = `
    <div class="p-3 rounded-xl border ${sumCls} text-[11px] leading-relaxed">${escapeHtml(r.summary || '')}</div>
    <div class="overflow-x-auto rounded-xl border border-slate-800 bg-slate-950/70 p-2.5">
      <table class="w-full text-left text-[11px]">
        <thead class="text-slate-400">
          <tr><th class="pb-1 pr-2">路由</th><th class="pb-1 pr-2">端口</th><th class="pb-1 pr-2">解析 IP</th><th class="pb-1 pr-2">状态</th><th class="pb-1 pr-2">RTT</th><th class="pb-1">细节</th></tr>
        </thead>
        <tbody>${rows}</tbody>
      </table>
    </div>
  `;
}

async function sendVowifiSms() {
  const toEl = document.getElementById('vowifi-sms-to');
  const txtEl = document.getElementById('vowifi-sms-text');
  const to = (toEl ? toEl.value : '').trim();
  const text = (txtEl ? txtEl.value : '').trim();
  if (!to || !text) {
    showToast('请填写收件号码和短信内容', false);
    return;
  }
  return withBusy(null, async () => {
    showToast('正在通过 VoWiFi IMS 发送短信...');
    const res = await apiCall('vowifi.send_sms', { to, text });
    if (res && res.ok) {
      showToast(res.msg || '短信已发送');
      if (txtEl) txtEl.value = '';
      loadVowifiMessages();
    } else {
      showToast('发送失败: ' + ((res && res.error) || ''), false);
    }
  }, '发送中...', 'vowifi.send_sms');
}

function setVowifiInboxView(mode) {
  vowifiInboxView = mode === 'timeline' ? 'timeline' : 'threads';
  const pane = document.getElementById('vowifi-inbox-pane');
  const detail = document.getElementById('vowifi-thread-detail');
  const mainCol = document.getElementById('vowifi-inbox-main-col');
  const tl = document.getElementById('vowifi-messages-list');
  const bTh = document.getElementById('btn-vowifi-view-threads');
  const bTl = document.getElementById('btn-vowifi-view-timeline');
  if (pane) pane.classList.toggle('hidden', vowifiInboxView !== 'threads');
  if (detail) detail.classList.toggle('hidden', vowifiInboxView !== 'threads');
  if (tl) tl.classList.toggle('hidden', vowifiInboxView !== 'timeline');
  if (mainCol) {
    mainCol.classList.toggle('lg:col-span-8', vowifiInboxView === 'threads');
    mainCol.classList.toggle('lg:col-span-12', vowifiInboxView !== 'threads');
  }
  if (bTh) bTh.className = vowifiInboxView === 'threads'
    ? 'px-2.5 py-1 rounded-lg bg-cyan-600/30 text-cyan-200 border border-cyan-500/40 text-[11px] font-semibold transition'
    : 'px-2.5 py-1 rounded-lg bg-slate-800 text-slate-300 border border-slate-700 text-[11px] transition';
  if (bTl) bTl.className = vowifiInboxView === 'timeline'
    ? 'px-2.5 py-1 rounded-lg bg-cyan-600/30 text-cyan-200 border border-cyan-500/40 text-[11px] font-semibold transition'
    : 'px-2.5 py-1 rounded-lg bg-slate-800 text-slate-300 border border-slate-700 text-[11px] transition';
}

function onVowifiInboxFilterChange(debounced = false) {
  if (debounced) {
    if (vowifiSearchTimer) clearTimeout(vowifiSearchTimer);
    vowifiSearchTimer = setTimeout(() => loadVowifiMessages(false), 260);
    return;
  }
  loadVowifiMessages(false);
}

function _getVowifiInboxFilters() {
  return {
    card: ((document.getElementById('vowifi-inbox-card') || {}).value || '').trim(),
    channel: ((document.getElementById('vowifi-inbox-channel') || {}).value || 'all').trim(),
    kind: ((document.getElementById('vowifi-inbox-kind') || {}).value || 'all').trim(),
    query: ((document.getElementById('vowifi-inbox-search') || {}).value || '').trim(),
    include_cellular: true,
    limit: 200,
  };
}

function _deliveryPillHtml(m) {
  if (m.direction !== 'outbound') return '';
  if (m.delivery_status === 'ack') return '<span class="px-1.5 py-0.5 rounded text-[10px] bg-emerald-500/15 text-emerald-300 border border-emerald-500/30">RP-ACK</span>';
  if (m.delivery_status === 'failed') return `<span class="px-1.5 py-0.5 rounded text-[10px] bg-rose-500/15 text-rose-300 border border-rose-500/30" title="${escapeHtml(m.error || '')}">失败</span>`;
  return '<span class="px-1.5 py-0.5 rounded text-[10px] bg-cyan-500/15 text-cyan-300 border border-cyan-500/30">已接收</span>';
}

let _vowifiInboxReqSeq = 0;

async function loadVowifiMessages(forceCellular = false) {
  const reqSeq = ++_vowifiInboxReqSeq;
  const filters = _getVowifiInboxFilters();
  filters.force_cellular = !!forceCellular;
  const res = await apiCall('vowifi.inbox', filters);
  if (reqSeq !== _vowifiInboxReqSeq) return;
  if (!res || !res.ok) return;
  vowifiInboxData = res;
  renderVowifiInbox();
}

function renderVowifiInbox() {
  const res = vowifiInboxData || { threads: [], items: [], cards: [], total_unread: 0 };
  const threads = Array.isArray(res.threads) ? res.threads : [];
  const items = Array.isArray(res.items) ? res.items : [];
  const cards = Array.isArray(res.cards) ? res.cards : [];
  const totalUnread = Number(res.total_unread || 0);

  const unreadBadge = document.getElementById('vowifi-unread-badge');
  if (unreadBadge) {
    unreadBadge.classList.toggle('hidden', totalUnread <= 0);
    unreadBadge.textContent = `${totalUnread} 未读`;
  }
  const tabUnread = document.getElementById('esim-tab-unread-badge');
  if (tabUnread) {
    tabUnread.classList.toggle('hidden', totalUnread <= 0);
    tabUnread.textContent = String(totalUnread);
  }
  const navUnread = document.getElementById('nav-vowifi-unread');
  if (navUnread) {
    navUnread.classList.toggle('hidden', totalUnread <= 0);
    navUnread.textContent = `${totalUnread}条`;
  }

  const cardSel = document.getElementById('vowifi-inbox-card');
  if (cardSel) {
    const prev = cardSel.value;
    cardSel.innerHTML = '<option value="">全部卡片</option>' + cards.map(c => (
      `<option value="${escapeHtml(c.key)}">${escapeHtml(`${c.label}${c.card_phone ? ` (${c.card_phone})` : (c.iccid_masked ? ` (…${c.iccid_masked.slice(-4)})` : '')} · ${c.count}`)}</option>`
    )).join('');
    cardSel.value = cards.some(c => c.key === prev) ? prev : '';
  }

  if (threads.length && (!vowifiActiveThreadId || !threads.some(t => t.thread_id === vowifiActiveThreadId))) {
    vowifiActiveThreadId = threads[0].thread_id;
  }

  const thList = document.getElementById('vowifi-threads-list');
  if (thList) {
    if (!threads.length) {
      thList.innerHTML = '<div class="text-slate-500 text-center py-6">暂无会话记录</div>';
    } else {
      thList.innerHTML = threads.map(th => {
        const active = th.thread_id === vowifiActiveThreadId;
        const cls = active
          ? 'bg-cyan-950/50 border-cyan-500/50'
          : 'bg-slate-900/75 border-slate-800 hover:border-slate-700';
        const unBadge = th.unread_count > 0
          ? `<span class="px-1.5 py-0.5 rounded-full text-[10px] font-mono bg-emerald-500 text-black font-bold">${th.unread_count}</span>`
          : '';
        const otpTag = th.last_otp
          ? `<span class="px-1.5 py-0.5 rounded text-[10px] font-mono bg-cyan-500/20 text-cyan-200 border border-cyan-500/40">${escapeHtml(th.last_otp)}</span>`
          : '';
        return `
          <div onclick="selectVowifiThread('${escapeJs(th.thread_id)}')" class="p-2.5 rounded-xl border ${cls} cursor-pointer space-y-1 transition">
            <div class="flex items-center justify-between gap-1.5">
              <span class="font-mono font-semibold text-white truncate">${escapeHtml(th.peer || '未知')}</span>
              <div class="flex items-center gap-1 shrink-0">${otpTag}${unBadge}</div>
            </div>
            <div class="flex items-center justify-between text-[10px] text-slate-400">
              <span class="truncate">${escapeHtml(th.card_label || '')}${th.card_phone ? ` (${escapeHtml(th.card_phone)})` : ''} · ${escapeHtml((th.channels || []).map(ch => ch === 'cellular' ? '蜂窝' : 'VoWiFi').join('/'))}</span>
              <span class="font-mono shrink-0">${escapeHtml((th.last_time || '').slice(5, 16))}</span>
            </div>
            <div class="text-[11px] text-slate-300 truncate">${escapeHtml(th.last_text || '')}</div>
          </div>
        `;
      }).join('');
    }
  }

  const detailEl = document.getElementById('vowifi-thread-detail');
  if (detailEl) {
    const activeTh = threads.find(t => t.thread_id === vowifiActiveThreadId);
    if (!activeTh) {
      detailEl.innerHTML = '<div class="text-slate-500 text-center py-10">暂无会话内容</div>';
    } else {
      const bubbles = (activeTh.messages || []).map(m => {
        const isOut = m.direction === 'outbound';
        const alignCls = isOut ? 'ml-6 bg-cyan-950/45 border-cyan-700/50' : 'mr-6 bg-slate-900/90 border-slate-800';
        const chTag = m.channel === 'cellular'
          ? '<span class="px-1 py-0.5 rounded text-[9px] bg-indigo-500/20 text-indigo-300 border border-indigo-500/30">蜂窝</span>'
          : '<span class="px-1 py-0.5 rounded text-[9px] bg-emerald-500/15 text-emerald-300 border border-emerald-500/30">VoWiFi</span>';
        const otpBtn = m.otp_code
          ? `<button onclick="copyText('${escapeJs(m.otp_code)}', '验证码')" class="px-2 py-0.5 rounded bg-cyan-500/25 hover:bg-cyan-500/35 text-cyan-200 border border-cyan-500/40 font-mono text-[10px]">复制 ${escapeHtml(m.otp_code)} 📋</button>`
          : '';
        return `
          <div class="p-2.5 rounded-xl border ${alignCls} space-y-1">
            <div class="flex flex-wrap items-center justify-between gap-1.5 text-[10px] text-slate-400">
              <div class="flex items-center gap-1.5">${chTag}<span>${isOut ? '发出' : (m.kind === 'call' ? '来电' : '收到')}</span>${_deliveryPillHtml(m)}${otpBtn}</div>
              <span class="font-mono text-slate-500">${escapeHtml(m.time || '')}</span>
            </div>
            <div class="text-slate-100 break-words leading-relaxed">${escapeHtml(m.text || '')}</div>
          </div>
        `;
      }).join('');
      detailEl.innerHTML = `
        <div class="flex flex-wrap items-center justify-between gap-2 pb-2 border-b border-slate-800">
          <div class="font-mono font-bold text-white">${escapeHtml(activeTh.peer || '')}</div>
          <span class="text-[10px] text-slate-400">${escapeHtml(activeTh.card_label || '')}${activeTh.card_phone ? ` · <span class="font-mono text-emerald-300">${escapeHtml(activeTh.card_phone)}</span>` : ''} (${activeTh.total_count || 0} 条)</span>
        </div>
        <div class="space-y-2">${bubbles}</div>
      `;
    }
  }

  const listEl = document.getElementById('vowifi-messages-list');
  if (listEl) {
    if (!items.length) {
      listEl.innerHTML = '<div class="text-slate-500 text-center py-4">暂无 VoWiFi 或蜂窝短信记录</div>';
    } else {
      listEl.innerHTML = items.map(m => {
        const dirLabel = m.kind === 'call' ? '📞 来电拒接' : (m.direction === 'outbound' ? '📤 已发送' : '📥 收到短信');
        const dirCls = m.kind === 'call' ? 'bg-amber-500/15 text-amber-300 border-amber-500/30' : (m.direction === 'outbound' ? 'bg-cyan-500/15 text-cyan-300 border-cyan-500/30' : 'bg-emerald-500/15 text-emerald-300 border-emerald-500/30');
        const chTag = m.channel === 'cellular'
          ? '<span class="px-1.5 py-0.5 rounded text-[10px] bg-indigo-500/20 text-indigo-300 border border-indigo-500/30">蜂窝</span>'
          : '<span class="px-1.5 py-0.5 rounded text-[10px] bg-slate-800 text-slate-300 border border-slate-700">VoWiFi</span>';
        const otpBtn = m.otp_code
          ? `<button onclick="copyText('${escapeJs(m.otp_code)}', '验证码')" class="px-2 py-0.5 rounded bg-cyan-500/20 hover:bg-cyan-500/30 text-cyan-200 border border-cyan-500/40 font-mono">复制验证码 ${escapeHtml(m.otp_code)} 📋</button>`
          : '';
        return `
          <div class="p-3 rounded-xl bg-slate-900/75 border border-slate-800 space-y-1">
            <div class="flex flex-wrap items-center justify-between gap-2">
              <div class="flex flex-wrap items-center gap-1.5">
                <span class="px-1.5 py-0.5 rounded text-[10px] border ${dirCls}">${dirLabel}</span>
                ${chTag}
                <span class="px-1.5 py-0.5 rounded text-[10px] bg-slate-800 text-slate-300">${escapeHtml(m.card_label || '')}${m.card_phone ? ` · ${escapeHtml(m.card_phone)}` : ''}</span>
                <span class="font-mono font-semibold text-white">${escapeHtml(m.peer || '未知')}</span>
                ${_deliveryPillHtml(m)}
                ${otpBtn}
              </div>
              <span class="text-[10px] font-mono text-slate-500">${escapeHtml(m.time || '')}</span>
            </div>
            <div class="text-slate-200 break-words leading-relaxed">${escapeHtml(m.text || '')}</div>
          </div>
        `;
      }).join('');
    }
  }
}

async function selectVowifiThread(threadId) {
  vowifiActiveThreadId = threadId;
  const threads = (vowifiInboxData && vowifiInboxData.threads) || [];
  const th = threads.find(t => t.thread_id === threadId);
  const toEl = document.getElementById('vowifi-sms-to');
  if (th && toEl && /^\+?[0-9]{3,20}$/.test(String(th.peer || '').trim())) {
    toEl.value = th.peer.trim();
  }
  renderVowifiInbox();
  if (th && th.unread_count > 0) {
    await apiCall('vowifi.mark_read', { peer: th.peer, iccid_masked: th.iccid_masked || '' });
    loadVowifiMessages(false);
  }
}

async function markAllVowifiRead() {
  const res = await apiCall('vowifi.mark_read', { all: true });
  if (res && res.ok) {
    showToast(`已标记 ${res.marked || 0} 条消息为已读`);
    loadVowifiMessages(false);
  }
}

async function exportVowifiMessages(fmt) {
  const filters = _getVowifiInboxFilters();
  filters.format = fmt || 'html';
  showToast(`正在生成 ${String(filters.format).toUpperCase()} 归档文件...`);
  const res = await apiCall('vowifi.export_messages', filters);
  if (!res || !res.ok || !res.content) {
    showToast((res && res.error) || '导出失败', false);
    return;
  }
  const blob = new Blob([res.content], { type: res.mime || 'text/plain;charset=utf-8' });
  const url = URL.createObjectURL(blob);
  const a = document.createElement('a');
  a.href = url;
  a.download = res.filename || `u30air-sms.${filters.format}`;
  document.body.appendChild(a);
  a.click();
  a.remove();
  setTimeout(() => URL.revokeObjectURL(url), 1000);
  showToast(`已导出 ${res.count || 0} 条记录 (${res.filename})`);
}

async function clearVowifiMessages() {
  if (!confirm('确定清空所有已记录的 VoWiFi 短信与来电记录吗？')) return;
  const res = await apiCall('vowifi.messages_clear', {});
  if (res && res.ok) {
    showToast(res.msg || '已清空记录');
    loadVowifiMessages();
  } else {
    showToast('清空失败: ' + ((res && res.error) || ''), false);
  }
}

function initWebUI() {
  checkAuthStatus();
  renderTrafficChart();
}
if (document.readyState === 'loading') {
  window.addEventListener('DOMContentLoaded', initWebUI, { once: true });
} else {
  initWebUI();
}
