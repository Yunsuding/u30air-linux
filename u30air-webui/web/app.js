// U30 Air WebUI — Core Shell, Global Event Delegation & Lazy ES Module Loader
// Strict CSP compatible (script-src 'self', zero inline event attributes, zero personal strings)

const MODULE_VERSIONS = {"cellular_sim.js": "36a9fd7b", "esim_vowifi.js": "0d83b5d8", "lan_wifi.js": "edb2cc9d", "power_system.js": "423f1055", "sms_comm.js": "86daf5d1", "voice_pcm.js": "340a7634", "vpn.js": "3e083c92"};
const PANEL_VERSIONS = {"at.html": "3efb2b9f", "backup.html": "084ad5d3", "esim.html": "d6d03107", "network.html": "e2684df4", "power.html": "06d391ac", "sms.html": "7e8d266a", "system.html": "11cad050", "traffic.html": "b51fbc81", "vpn.html": "9663e05e", "wifi.html": "3f42cf16"};

// Network, eSIM and IMS are loaded independently. A save invalidates reads
// that started before it, so changing tabs cannot undo the standby lock.
const sim2Standby = {
  info: {},
  revision: 0,
  saving: false,
  get active() { return this.info.active === true; },
  get protected() { return this.saving || this.active || this.info.protected === true || this.info.enabled === true; },
  update(status, revision) {
    if (!status || this.saving || revision !== this.revision) return;
    this.info = status;
  },
};

const TAB_MODULES = {
  overview: [],
  network: ['cellular_sim.js'],
  traffic: ['cellular_sim.js'],
  sms: ['sms_comm.js'],
  at: ['sms_comm.js'],
  wifi: ['lan_wifi.js', 'cellular_sim.js'],
  vpn: ['vpn.js'],
  esim: ['esim_vowifi.js', 'sms_comm.js'],
  power: ['power_system.js'],
  system: ['power_system.js'],
  backup: ['power_system.js']
};

const ACTION_MODULE_MAP = {
  // cellular_sim.js
  loadCellularHealth: 'cellular_sim.js',
  fastRedialCellular: 'cellular_sim.js',
  toggleAirplaneMode: 'cellular_sim.js',
  loadSimOverview: 'cellular_sim.js',
  toggleSimStandby: 'cellular_sim.js',
  enableDualSimHot: 'cellular_sim.js',
  probeSimSlot: 'cellular_sim.js',
  switchActiveSim: 'cellular_sim.js',
  openFlashSwitchModal: 'cellular_sim.js',
  closeFlashSwitchModal: 'cellular_sim.js',
  submitFlashSwitch: 'cellular_sim.js',
  cancelFlashSwitch: 'cellular_sim.js',
  setDefaultSimSlot: 'cellular_sim.js',
  toggleSlotRadio: 'cellular_sim.js',
  toggleSlotVoice: 'cellular_sim.js',
  openSimProfileModal: 'cellular_sim.js',
  closeSimProfileModal: 'cellular_sim.js',
  submitSimProfile: 'cellular_sim.js',
  loadSlotApnForm: 'cellular_sim.js',
  loadNetworkTab: 'cellular_sim.js',
  toggleMobileData: 'cellular_sim.js',
  saveBandLock: 'cellular_sim.js',
  quickLockBand: 'cellular_sim.js',
  applyNetMode: 'cellular_sim.js',
  saveApnConfig: 'cellular_sim.js',
  loadTrafficStats: 'cellular_sim.js',
  saveTrafficQuota: 'cellular_sim.js',
  renderNfcStatus: 'cellular_sim.js',
  loadNfcStatus: 'cellular_sim.js',
  toggleNfcPower: 'cellular_sim.js',
  writeNfcTag: 'cellular_sim.js',
  onNfcCustomModeChange: 'cellular_sim.js',
  writeNfcCustom: 'cellular_sim.js',

  // sms_comm.js
  onSmsSlotChange: 'sms_comm.js',
  loadSmsTab: 'sms_comm.js',
  fetchSmsList: 'sms_comm.js',
  sendSms: 'sms_comm.js',
  deleteSms: 'sms_comm.js',
  deleteAllSms: 'sms_comm.js',
  openEsimForwarding: 'sms_comm.js',
  openCardForwardConfig: 'sms_comm.js',
  selectCardForwardTarget: 'sms_comm.js',
  saveCardForwardRoute: 'sms_comm.js',
  deleteCardForwardRoute: 'sms_comm.js',
  clearCardForwardChannel: 'sms_comm.js',
  testCardForwardRoute: 'sms_comm.js',
  testCardTelegramBot: 'sms_comm.js',
  syncSmsPushSummary: 'sms_comm.js',
  loadCommPushConfig: 'sms_comm.js',
  saveCommPushConfig: 'sms_comm.js',
  testCommPush: 'sms_comm.js',
  testTelegramBot: 'sms_comm.js',
  clearPushChannel: 'sms_comm.js',
  retryCommPushNow: 'sms_comm.js',
  quickUssd: 'sms_comm.js',
  sendUssdCode: 'sms_comm.js',
  cancelUssdSession: 'sms_comm.js',
  loadCallStatus: 'sms_comm.js',
  dialVoiceCall: 'sms_comm.js',
  sendCallDtmf: 'sms_comm.js',
  hangupVoiceCall: 'sms_comm.js',
  loadAtHistory: 'sms_comm.js',
  execAtCmd: 'sms_comm.js',
  submitAtCmd: 'sms_comm.js',
  clearAtTerminal: 'sms_comm.js',

  // lan_wifi.js
  toggleBlocklistPanel: 'lan_wifi.js',
  fetchWifiClients: 'lan_wifi.js',
  renderLanPolicies: 'lan_wifi.js',
  fillQuickStaticIp: 'lan_wifi.js',
  clearBindForm: 'lan_wifi.js',
  prefillBindForm: 'lan_wifi.js',
  quickSetClientGroup: 'lan_wifi.js',
  submitClientBind: 'lan_wifi.js',
  removeClientBind: 'lan_wifi.js',
  kickClient: 'lan_wifi.js',
  blockClient: 'lan_wifi.js',
  unblockClient: 'lan_wifi.js',
  onWifiBandOrCountryChange: 'lan_wifi.js',
  loadWifiTab: 'lan_wifi.js',
  saveWifiConfig: 'lan_wifi.js',
  toggleWifiPower: 'lan_wifi.js',
  scanWifiNetworks: 'lan_wifi.js',
  submitManualJoinWifi: 'lan_wifi.js',
  promptJoinWifi: 'lan_wifi.js',

  // vpn.js
  switchVpnSubTab: 'vpn.js',
  loadFullVpnData: 'vpn.js',
  loadVpnNodes: 'vpn.js',
  updateDualGroupSummary: 'vpn.js',
  quickSwitchVpnGroup: 'vpn.js',
  jumpToLanPolicyCard: 'vpn.js',
  renderNodesForCurrentGroup: 'vpn.js',
  testSingleNodeDelay: 'vpn.js',
  testAllNodesDelay: 'vpn.js',
  selectVpnNode: 'vpn.js',
  changeVpnProfile: 'vpn.js',
  fetchExitIp: 'vpn.js',
  toggleVpnService: 'vpn.js',
  toggleVpnKillswitch: 'vpn.js',
  loadVpnSubs: 'vpn.js',
  refreshAllSubs: 'vpn.js',
  refreshSingleSub: 'vpn.js',
  deleteSingleSub: 'vpn.js',
  addSubscription: 'vpn.js',
  editSubscription: 'vpn.js',
  cancelSubscriptionEdit: 'vpn.js',
  loadVpnProfiles: 'vpn.js',
  addProfileDirect: 'vpn.js',
  removeVpnProfile: 'vpn.js',
  loadVpnEngines: 'vpn.js',
  checkMihomoUpdate: 'vpn.js',
  startMihomoUpdate: 'vpn.js',
  installVpnEngine: 'vpn.js',
  fetchVpnLogs: 'vpn.js',

  // esim_vowifi.js
  jumpToEsimTab: 'esim_vowifi.js',
  onEsimSlotChange: 'esim_vowifi.js',
  copyEsimEid: 'esim_vowifi.js',
  onEsimQrFileSelect: 'esim_vowifi.js',
  onEsimQrDragOver: 'esim_vowifi.js',
  onEsimQrDragLeave: 'esim_vowifi.js',
  onEsimQrDrop: 'esim_vowifi.js',
  onEsimLpaInput: 'esim_vowifi.js',
  syncLpaFromParts: 'esim_vowifi.js',
  clearEsimForm: 'esim_vowifi.js',
  loadSimKeepalive: 'esim_vowifi.js',
  openKeepaliveModal: 'esim_vowifi.js',
  closeKeepaliveModal: 'esim_vowifi.js',
  setKeepaliveQuickDays: 'esim_vowifi.js',
  saveKeepaliveModal: 'esim_vowifi.js',
  promptSimKeepalive: 'esim_vowifi.js',
  saveEsimDefaultSmdp: 'esim_vowifi.js',
  touchSimKeepalive: 'esim_vowifi.js',
  resetStandbyEsimSlot: 'esim_vowifi.js',
  loadEsimOverview: 'esim_vowifi.js',
  onEsimDownloadOptions: 'esim_vowifi.js',
  submitEsimDownload: 'esim_vowifi.js',
  toggleEsimProfile: 'esim_vowifi.js',
  promptEsimNickname: 'esim_vowifi.js',
  promptEsimPhone: 'esim_vowifi.js',
  confirmDeleteEsimProfile: 'esim_vowifi.js',
  processEsimNotifications: 'esim_vowifi.js',
  removeEsimNotifications: 'esim_vowifi.js',
  switchEsimSubtab: 'esim_vowifi.js',
  getActiveEsimSubtab: 'esim_vowifi.js',
  closeEsimOpModal: 'esim_vowifi.js',
  refreshEsimWorkspace: 'esim_vowifi.js',
  copyHeroVowifiMsisdn: 'esim_vowifi.js',
  openCardInbox: 'esim_vowifi.js',
  stopVowifiPolling: 'esim_vowifi.js',
  loadVowifiStatus: 'esim_vowifi.js',
  renderVowifiStatus: 'esim_vowifi.js',
  exportVowifiDiagnostics: 'esim_vowifi.js',
  readVowifiProfiles: 'esim_vowifi.js',
  endVowifiRecording: 'esim_vowifi.js',
  onVowifiMultiChange: 'esim_vowifi.js',
  onVowifiPresetChange: 'esim_vowifi.js',
  onVowifiRouteModeChange: 'esim_vowifi.js',
  onVowifiTargetLangChange: 'esim_vowifi.js',
  armVowifiVoiceOtp: 'esim_vowifi.js',
  disarmVowifiVoiceOtp: 'esim_vowifi.js',
  testVowifiGemini: 'esim_vowifi.js',
  retranscribeVowifiVoice: 'esim_vowifi.js',
  saveCurrentVowifiPolicy: 'esim_vowifi.js',
  deleteVowifiPolicy: 'esim_vowifi.js',
  deleteSelectedVowifiPolicy: 'esim_vowifi.js',
  selectVowifiCardTarget: 'esim_vowifi.js',
  openCardVowifiConfig: 'esim_vowifi.js',
  saveVowifiConfig: 'esim_vowifi.js',
  controlVowifiService: 'esim_vowifi.js',
  sendVowifiUssd: 'esim_vowifi.js',
  checkVowifiEntitlement: 'esim_vowifi.js',
  controlVowifiCall: 'esim_vowifi.js',
  toggleVowifiAudio: 'esim_vowifi.js',
  runVowifiSimCheck: 'esim_vowifi.js',
  runVowifiProbe: 'esim_vowifi.js',
  sendVowifiSms: 'esim_vowifi.js',
  setVowifiInboxView: 'esim_vowifi.js',
  onVowifiInboxFilterChange: 'esim_vowifi.js',
  loadVowifiMessages: 'esim_vowifi.js',
  selectVowifiThread: 'esim_vowifi.js',
  showVowifiThreadList: 'esim_vowifi.js',
  openVowifiMobileCompose: 'esim_vowifi.js',
  markAllVowifiRead: 'esim_vowifi.js',
  exportVowifiMessages: 'esim_vowifi.js',
  clearVowifiMessages: 'esim_vowifi.js',

  // power_system.js
  quickAction: 'power_system.js',
  loadPowerTab: 'power_system.js',
  toggleCpuEcoMode: 'power_system.js',
  toggleRpsAccel: 'power_system.js',
  toggleAutoHizDrain: 'power_system.js',
  triggerHizDrainAction: 'power_system.js',
  togglePowerOnCharger: 'power_system.js',
  saveWifiIdlePolicy: 'power_system.js',
  quickSetLedMode: 'power_system.js',
  onChargeCapInput: 'power_system.js',
  applyPowerPreset: 'power_system.js',
  toggleFullOnceCharge: 'power_system.js',
  toggleManualChargePause: 'power_system.js',
  savePowerConfig: 'power_system.js',
  saveCpuConfig: 'power_system.js',
  checkBluetoothStatus: 'power_system.js',
  toggleBluetoothService: 'power_system.js',
  loadLogStatus: 'power_system.js',
  cleanLogsNow: 'power_system.js',
  saveLogPolicy: 'power_system.js',
  exportBackup: 'power_system.js',
  importBackupFile: 'power_system.js',
  loadSysTab: 'power_system.js',
  saveSysBasic: 'power_system.js',
  fetchSysLogs: 'power_system.js',
  checkUpdate: 'power_system.js'
};

let isAuthed = false;
let pollTimer = null;
let netTimer = null;
let currentActiveTab = 'overview';
let _overviewInFlight = null;
let _netInFlight = false;
let _toastTimer = null;
let _authPromptActive = false;
let _lastAuthPromptAt = 0;
let _authEpoch = 0;
let _lastActionElement = null;
let _pwdModalOpener = null;
let _pwdModalSeq = 0;
let _delegationInitialized = false;

// 跨模块共享的自适应 VPN / LAN 策略组元数据状态
window.currentVpnProfileId = 'mihomo';
window.currentVpnNodesData = null;
window.currentLanPolicies = { default_group: 'PROXY', clients: [] };
window.currentUiMeta = {};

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
  return escapeHtml(str);
}

function dataArgs(...args) {
  return `data-args="${escapeHtml(JSON.stringify(args))}"`;
}

// =========================================================================
// 原生 ES Module 懒加载器与全局事件委托引擎 (Strict CSP script-src 'self')
// =========================================================================
const _moduleLoadPromises = new Map();
const _registeredActions = Object.create(null);

function registerActions(map) {
  if (!map || typeof map !== 'object') return;
  Object.keys(map).forEach(name => {
    const fn = map[name];
    if (typeof fn === 'function') {
      _registeredActions[name] = fn;
      window[name] = fn;
    }
  });
}

async function ensureModule(modFile) {
  if (!modFile) return;
  if (_moduleLoadPromises.has(modFile)) {
    return _moduleLoadPromises.get(modFile);
  }
  const ver = MODULE_VERSIONS[modFile] || '';
  const url = `/modules/${modFile}${ver ? '?v=' + ver : ''}`;
  const p = import(url).catch(err => {
    _moduleLoadPromises.delete(modFile);
    console.error(`Failed to load module ${url}:`, err);
    showToast(`模块加载失败 (${modFile})，请刷新页面重试`, false);
    throw err;
  });
  _moduleLoadPromises.set(modFile, p);
  return p;
}

async function ensureTabModule(tabId) {
  const mods = TAB_MODULES[tabId] || [];
  if (!mods.length) return;
  await Promise.all(mods.map(m => ensureModule(m)));
}

const VALID_TABS = ['overview', 'network', 'esim', 'sms', 'at', 'traffic', 'wifi', 'vpn', 'power', 'system', 'backup'];
const _panelLoadPromises = new Map();
const _loadedPanels = new Set(['overview']);

async function ensureTabPanel(tabId) {
  if (!tabId || _loadedPanels.has(tabId)) return true;
  const el = document.getElementById(`panel-${tabId}`);
  if (!el) return false;
  const isLazy = typeof el.getAttribute === 'function' ? el.getAttribute('data-panel-lazy') : el.dataset?.panelLazy;
  if (!isLazy) {
    _loadedPanels.add(tabId);
    return true;
  }
  if (_panelLoadPromises.has(tabId)) {
    return _panelLoadPromises.get(tabId);
  }
  const file = `${tabId}.html`;
  const ver = PANEL_VERSIONS[file] || '';
  const url = `/panels/${file}${ver ? '?v=' + ver : ''}`;
  el.innerHTML = '<div class="glass-card rounded-2xl p-6 text-center text-xs text-slate-400">正在加载页面模块...</div>';
  const p = (async () => {
    try {
      const resp = await fetch(url, { credentials: 'same-origin' });
      if (!resp.ok) throw new Error(`HTTP ${resp.status}`);
      const html = await resp.text();
      el.innerHTML = html;
      el.removeAttribute?.('data-panel-lazy');
      if (el.dataset) delete el.dataset.panelLazy;
      _loadedPanels.add(tabId);
      if (window.currentUiMeta && Object.keys(window.currentUiMeta).length) {
        applyUiMeta(window.currentUiMeta);
      }
      return true;
    } catch (err) {
      _panelLoadPromises.delete(tabId);
      console.error(`Failed to load panel ${url}:`, err);
      el.innerHTML = `<div class="glass-card rounded-2xl p-6 text-center space-y-3 text-xs"><div class="text-rose-300 font-semibold">页面模板加载失败 (${escapeHtml(file)})</div><button type="button" data-action="switchTab" data-arg="${escapeAttr(tabId)}" class="px-4 py-1.5 rounded-xl bg-slate-800 hover:bg-slate-700 text-slate-200 border border-slate-700 transition">重新加载页面</button></div>`;
      showToast(`页面模板加载失败 (${file})，请重试`, false);
      return false;
    }
  })();
  _panelLoadPromises.set(tabId, p);
  return p;
}

function parseHashRoute(hashStr = (typeof location !== 'undefined' ? location.hash : '')) {
  const cleaned = String(hashStr || '').replace(/^#\/?/, '').trim();
  if (!cleaned) return { tab: 'overview', subtab: '' };
  const parts = cleaned.split('/').filter(Boolean);
  const rawTab = (parts[0] || '').toLowerCase();
  const tab = VALID_TABS.includes(rawTab) ? rawTab : 'overview';
  const subtab = (tab === 'esim' || tab === 'vpn') && parts[1]
    ? String(parts[1]).toLowerCase().replace(/[^a-z0-9_-]/g, '')
    : '';
  return { tab, subtab };
}

function syncUrlHash(tab, subtab = '', replace = false) {
  if (typeof location === 'undefined') return;
  const targetTab = VALID_TABS.includes(tab) ? tab : 'overview';
  const cleanSub = (targetTab === 'esim' || targetTab === 'vpn')
    ? String(subtab || '').toLowerCase().replace(/[^a-z0-9_-]/g, '')
    : '';
  const targetHash = targetTab === 'overview'
    ? '#overview'
    : (cleanSub ? `#${targetTab}/${cleanSub}` : `#${targetTab}`);
  if (location.hash === targetHash) return;
  try {
    if (typeof history !== 'undefined') {
      if (replace && typeof history.replaceState === 'function') {
        history.replaceState(null, '', targetHash);
        return;
      }
      if (!replace && typeof history.pushState === 'function') {
        history.pushState(null, '', targetHash);
        return;
      }
    }
    location.hash = targetHash;
  } catch (_) {}
}

async function invokeAction(name, ...args) {
  if (!name) return;
  let fn = _registeredActions[name];
  if (!fn && typeof window[name] === 'function' && !window[name]._isLazyStub) {
    fn = window[name];
  }
  if (!fn && ACTION_MODULE_MAP[name]) {
    const savedEl = _lastActionElement;
    await ensureModule(ACTION_MODULE_MAP[name]);
    _lastActionElement = savedEl;
    fn = _registeredActions[name] || (typeof window[name] === 'function' && !window[name]._isLazyStub ? window[name] : null);
  }
  if (typeof fn !== 'function') {
    console.warn('Unresolved action:', name);
    return;
  }
  return fn(...args);
}

function _parseActionArgs(el) {
  if (el.dataset.args !== undefined && el.dataset.args !== '') {
    try {
      const parsed = JSON.parse(el.dataset.args);
      return Array.isArray(parsed) ? parsed : [parsed];
    } catch (err) {
      console.warn('Invalid data-args JSON:', el.dataset.args, err);
    }
  }
  const out = [];
  if (el.dataset.arg !== undefined) {
    out.push(el.dataset.arg);
    if (el.dataset.arg2 !== undefined) {
      out.push(el.dataset.arg2);
      if (el.dataset.arg3 !== undefined) {
        out.push(el.dataset.arg3);
      }
    }
  }
  return out;
}

function copySelfText(label, el) {
  if (el) copyToClipboard(el.innerText, label || '内容');
}

function copyElemText(targetId, label) {
  const t = targetId ? document.getElementById(targetId) : null;
  if (t) copyToClipboard(t.innerText, label || '内容');
}

function syncPercentLabel(el) {
  const targetId = el && el.dataset ? el.dataset.target : '';
  const t = targetId ? document.getElementById(targetId) : null;
  if (t) t.innerText = `${el.value}%`;
}

function triggerQrFilePicker() {
  const f = document.getElementById('esim-qr-file');
  if (f) f.click();
}

function syncMobileModalViewport() {
  const rootStyle = document?.documentElement?.style;
  if (!rootStyle || typeof document.querySelector !== 'function') return;
  const openModal = document.querySelector('.mobile-modal-scroll:not(.hidden)');
  const vv = typeof window !== 'undefined' ? window.visualViewport : null;
  const vvH = (vv && Number.isFinite(vv.height) && vv.height > 0) ? Math.round(vv.height) : 0;
  const vvTop = (vv && Number.isFinite(vv.offsetTop) && vv.offsetTop >= 0) ? Math.round(vv.offsetTop) : 0;
  const isCompact = typeof window !== 'undefined' && (window.innerWidth < 640 || window.innerHeight <= 600 || (vvH > 0 && vvH <= 600));
  if (vvH && isCompact && Number.isFinite(window.innerHeight)) {
    const kbBottom = Math.max(0, Math.round(window.innerHeight - (vvTop + vvH)));
    if (kbBottom > 0) rootStyle.setProperty('--vv-bottom', `${kbBottom}px`);
    else rootStyle.removeProperty('--vv-bottom');
  } else {
    rootStyle.removeProperty('--vv-bottom');
  }
  if (!openModal || !vvH || !isCompact) {
    rootStyle.removeProperty('--vvh');
    rootStyle.removeProperty('--vv-top');
    return;
  }
  rootStyle.setProperty('--vvh', `${vvH}px`);
  rootStyle.setProperty('--vv-top', `${vvTop}px`);
}

function initDelegatedEvents() {
  if (_delegationInitialized) return;
  _delegationInitialized = true;

  document.addEventListener('click', e => {
    const el = e.target && e.target.closest ? e.target.closest('[data-action]') : null;
    if (!el || el.disabled) return;
    if (el.dataset.selfOnly === '1' && e.target !== el) return;
    if (el.dataset.stopProp === '1') e.stopPropagation();

    const action = el.dataset.action;
    if (!action) return;

    _lastActionElement = el;
    try {
      if (action === 'copySelfText') {
        copySelfText(el.dataset.arg, el);
        return;
      }
      const args = _parseActionArgs(el);
      Promise.resolve(invokeAction(action, ...args)).finally(() => {
        if (_lastActionElement === el) _lastActionElement = null;
      });
    } catch (err) {
      _lastActionElement = null;
      console.error('Delegated click error:', action, err);
    }
  });

  document.addEventListener('change', e => {
    const el = e.target && e.target.closest ? e.target.closest('[data-change]') : null;
    if (!el || el.disabled) return;
    const action = el.dataset.change;
    if (!action) return;

    const passMode = el.dataset.pass || '';
    let args = [];
    if (passMode === 'value') args = [el.value, el, e];
    else if (passMode === 'checked') args = [!!el.checked, el, e];
    else if (passMode === 'event') args = [e, el];
    else if (el.dataset.args !== undefined || el.dataset.arg !== undefined) args = _parseActionArgs(el);

    _lastActionElement = el;
    Promise.resolve(invokeAction(action, ...args)).finally(() => {
      if (_lastActionElement === el) _lastActionElement = null;
    });
  });

  document.addEventListener('input', e => {
    const el = e.target && e.target.closest ? e.target.closest('[data-input]') : null;
    if (!el || el.disabled) return;
    const action = el.dataset.input;
    if (!action) return;

    if (action === 'syncPercentLabel') {
      syncPercentLabel(el);
      return;
    }

    const passMode = el.dataset.pass || '';
    let args = [];
    if (passMode === 'value') args = [el.value, el, e];
    else if (passMode === 'checked') args = [!!el.checked, el, e];
    else if (passMode === 'event') args = [e, el];
    else if (el.dataset.args !== undefined || el.dataset.arg !== undefined) args = _parseActionArgs(el);

    invokeAction(action, ...args);
  });

  document.addEventListener('keydown', e => {
    if (e.key !== 'Enter' || e.shiftKey || e.isComposing) return;
    const el = e.target && e.target.closest ? e.target.closest('[data-enter-action]') : null;
    if (!el || el.disabled) return;
    const action = el.dataset.enterAction;
    if (!action) return;
    e.preventDefault();
    _lastActionElement = el;
    const args = _parseActionArgs(el);
    Promise.resolve(invokeAction(action, ...args)).finally(() => {
      if (_lastActionElement === el) _lastActionElement = null;
    });
  });

  document.addEventListener('submit', e => {
    const form = e.target && e.target.closest ? e.target.closest('form[data-submit-action]') : null;
    if (!form) return;
    e.preventDefault();
    const action = form.dataset.submitAction;
    if (!action) return;
    _lastActionElement = form.querySelector('button[type="submit"]') || form;
    const args = _parseActionArgs(form);
    Promise.resolve(invokeAction(action, ...args)).finally(() => {
      if (_lastActionElement && (_lastActionElement === form || form.contains(_lastActionElement))) {
        _lastActionElement = null;
      }
    });
  });

  const loginBtn = typeof document.getElementById === 'function' ? document.getElementById('btn-login') : null;
  if (loginBtn) loginBtn.disabled = false;

  if (typeof window !== 'undefined' && typeof window.addEventListener === 'function') {
    window.visualViewport?.addEventListener('resize', syncMobileModalViewport);
    window.visualViewport?.addEventListener('scroll', syncMobileModalViewport);
    window.addEventListener('resize', syncMobileModalViewport);
  }
  syncMobileModalViewport();

  if (typeof MutationObserver === 'function' && typeof document.querySelectorAll === 'function') {
    const modalObs = new MutationObserver(syncMobileModalViewport);
    document.querySelectorAll('.mobile-modal-scroll').forEach(m => {
      modalObs.observe(m, { attributes: true, attributeFilter: ['class'] });
    });
  }

  let _focusScrollTimer = null;
  document.addEventListener('focusin', e => {
    const target = e.target;
    const modal = target && target.closest ? target.closest('.mobile-modal-scroll:not(.hidden)') : null;
    const vv = typeof window !== 'undefined' ? window.visualViewport : null;
    const vvH = (vv && Number.isFinite(vv.height) && vv.height > 0) ? Math.round(vv.height) : 0;
    const isCompact = typeof window !== 'undefined' && (window.innerWidth < 640 || window.innerHeight <= 600 || (vvH > 0 && vvH <= 600));
    if (_focusScrollTimer) {
      clearTimeout(_focusScrollTimer);
      _focusScrollTimer = null;
    }
    if (!isCompact) return;
    syncMobileModalViewport();
    if (!modal) return;
    _focusScrollTimer = setTimeout(() => {
      _focusScrollTimer = null;
      syncMobileModalViewport();
      if (document.activeElement === target && !modal.classList.contains('hidden') && typeof target.scrollIntoView === 'function') {
        try { target.scrollIntoView({ block: 'nearest' }); } catch (_err) {}
      }
    }, 120);
  });

  document.addEventListener('keydown', e => {
    if (e.key !== 'Tab') return;
    const activeModal = ['login-modal', 'password-modal']
      .map(id => (typeof document.getElementById === 'function' ? document.getElementById(id) : null))
      .find(m => m && !m.classList.contains('hidden') && typeof m.querySelectorAll === 'function');
    if (!activeModal) return;
    const focusables = Array.from(activeModal.querySelectorAll('input, button, select, textarea, a[href], [tabindex]:not([tabindex="-1"])'))
      .filter(el => !el.disabled && el.offsetParent !== null);
    if (!focusables.length) return;
    const first = focusables[0];
    const last = focusables[focusables.length - 1];
    const active = document.activeElement;
    if (!activeModal.contains(active)) {
      e.preventDefault();
      (e.shiftKey ? last : first).focus();
      return;
    }
    if (e.shiftKey && active === first) {
      e.preventDefault();
      last.focus();
    } else if (!e.shiftKey && active === last) {
      e.preventDefault();
      first.focus();
    }
  });

  if (typeof window !== 'undefined' && typeof window.addEventListener === 'function') {
    window.addEventListener('hashchange', () => {
      if (!isAuthed) return;
      const route = parseHashRoute();
      const curSub = route.tab === 'esim'
        ? (window.getActiveEsimSubtab?.() || 'euicc')
        : (route.tab === 'vpn' ? (window.getActiveVpnSubtab?.() || 'nodes') : '');
      const defaultSub = route.tab === 'esim' ? 'euicc' : (route.tab === 'vpn' ? 'nodes' : '');
      const targetSub = route.subtab || defaultSub;
      if (route.tab !== currentActiveTab || (targetSub && targetSub !== curSub)) {
        switchTab(route.tab, { subtab: route.subtab, skipHashSync: true });
      }
    });
  }
}

// =========================================================================
// 自适应策略组 UI 元数据驱动辅助函数 (ui_meta)
// =========================================================================
function getGroupIcon(groupName, meta = null) {
  if (groupName === 'DIRECT') return '⚡';
  const m = meta || window.currentUiMeta || {};
  if (m.group_icons && m.group_icons[groupName]) {
    return m.group_icons[groupName];
  }
  return '🚀';
}

function countRealGroupNodes(groupObj, allGroupNamesSet = null) {
  const nodes = (groupObj && Array.isArray(groupObj.nodes)) ? groupObj.nodes : [];
  return nodes.filter(n => {
    const nm = n && n.name ? n.name : '';
    if (!nm || nm === 'DIRECT' || nm === 'REJECT') return false;
    if (allGroupNamesSet && allGroupNamesSet.has(nm)) return false;
    return true;
  }).length;
}

function applyUiMeta(meta) {
  if (!meta || typeof meta !== 'object') return window.currentUiMeta;
  const merged = { ...(window.currentUiMeta || {}) };
  Object.keys(meta).forEach(k => {
    const v = meta[k];
    if (v !== undefined && v !== null && v !== '') {
      if (typeof v === 'object' && !Array.isArray(v)) {
        merged[k] = { ...(merged[k] || {}), ...v };
      } else {
        merged[k] = v;
      }
    }
  });
  window.currentUiMeta = merged;

  if (merged.vpn_subtitle) {
    const subEl = document.getElementById('vpn-header-subtitle');
    if (subEl) subEl.innerText = merged.vpn_subtitle;
  }
  if (merged.lan_title) {
    const titleEl = document.getElementById('lan-policy-title-text');
    if (titleEl) titleEl.innerText = merged.lan_title;
  }
  if (merged.profile_label) {
    const profEl = document.getElementById('vpn-cur-profile');
    if (profEl && (!window.currentVpnProfileId || window.currentVpnProfileId === 'mihomo')) {
      profEl.innerText = merged.profile_label;
    }
    const selProf = document.getElementById('vpn-select-profile');
    if (selProf) {
      Array.from(selProf.options).forEach(opt => {
        if (opt.value === 'mihomo') opt.textContent = merged.profile_label;
      });
    }
  }
  if (merged.lan_default_badge) {
    const badge = document.getElementById('policy-rules-badge');
    const clients = (window.currentLanPolicies && window.currentLanPolicies.clients) || [];
    if (badge && !clients.length) {
      badge.innerText = merged.lan_default_badge;
    }
  }
  return merged;
}

function syncGroupSelectOptions(groups, meta = null) {
  if (!Array.isArray(groups) || !groups.length) return;
  const m = meta ? applyUiMeta(meta) : (window.currentUiMeta || {});
  const namesSet = new Set(groups.map(g => g.name));

  const bindSel = document.getElementById('bind-dev-group');
  if (bindSel) {
    const curVal = bindSel.value;
    const opts = groups.map(g => {
      const icon = getGroupIcon(g.name, m);
      const sub = (m.group_subtitles && m.group_subtitles[g.name])
        ? m.group_subtitles[g.name]
        : `${countRealGroupNodes(g, namesSet)} 节点`;
      return `<option value="${escapeHtml(g.name)}">${escapeHtml(icon)} ${escapeHtml(g.name)} (${escapeHtml(sub)})</option>`;
    });
    opts.push('<option value="DIRECT">⚡ 纯直连 (DIRECT 不经过代理)</option>');
    bindSel.innerHTML = opts.join('');
    if (curVal && (curVal === 'DIRECT' || groups.some(g => g.name === curVal))) {
      bindSel.value = curVal;
    } else if (groups[0]) {
      bindSel.value = groups[0].name;
    }
  }

  const vpnGroupSel = document.getElementById('vpn-select-group');
  if (vpnGroupSel) {
    const prevGroup = vpnGroupSel.value;
    vpnGroupSel.innerHTML = groups.map(g => {
      const icon = getGroupIcon(g.name, m);
      return `<option value="${escapeHtml(g.name)}">${escapeHtml(icon)} ${escapeHtml(g.name)} (${(g.nodes || []).length}个节点)</option>`;
    }).join('');
    if (prevGroup && groups.some(g => g.name === prevGroup)) {
      vpnGroupSel.value = prevGroup;
    }
  }
}

// =========================================================================
// 安全 HTTP 请求、按钮并发锁与受控轮询器
// =========================================================================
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

async function fetchJson(url, fetchOpts = {}, opts = {}) {
  const timeoutMs = Number(opts.timeout || opts.timeoutMs || 25000);
  const reqEpoch = _authEpoch;
  const ctrl = typeof AbortController !== 'undefined' ? new AbortController() : null;
  const timer = (ctrl && timeoutMs > 0) ? setTimeout(() => ctrl.abort(), timeoutMs) : null;
  try {
    const reqInit = { ...fetchOpts };
    if (ctrl && !reqInit.signal) reqInit.signal = ctrl.signal;
    const resp = await fetch(url, reqInit);
    if (resp.status === 401 && !opts.skipAuthHandling) {
      if (reqEpoch === _authEpoch) {
        handleAuthRequired(true);
      }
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

const _busyLocks = new Set();
const _busyButtons = new WeakSet();

async function withBusy(btnOrId, asyncFn, busyLabel = '', lockKey = '') {
  let btn = null;
  if (typeof btnOrId === 'string' && btnOrId) {
    btn = document.getElementById(btnOrId);
  } else if (btnOrId && btnOrId.nodeType === 1) {
    btn = btnOrId;
  }
  if (!btn && _lastActionElement && _lastActionElement.tagName === 'BUTTON') {
    btn = _lastActionElement;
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

// =========================================================================
// Toast 通知与剪贴板工具
// =========================================================================
function showToast(msg, isSuccess = true) {
  const toast = document.getElementById('toast');
  const txtEl = document.getElementById('toast-text');
  const iconEl = document.getElementById('toast-icon');
  if (txtEl) txtEl.innerText = msg;
  const isOk = isSuccess !== false && isSuccess !== 'error';
  if (iconEl) iconEl.innerText = isOk ? '✅' : '⚠️';
  if (!toast) return;
  syncMobileModalViewport();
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
  } catch (_e) {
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

// =========================================================================
// 登录鉴权与密码管理
// =========================================================================
async function checkAuthStatus() {
  const reqEpoch = _authEpoch;
  const data = await fetchJson('/api/auth/status', {}, { skipAuthHandling: true, timeout: 15000 });
  if (reqEpoch !== _authEpoch) return;
  if (data && data.authenticated) {
    isAuthed = true;
    const authEpoch = ++_authEpoch;
    _authPromptActive = false;
    const passEl = document.getElementById('login-pass');
    if (passEl) passEl.value = '';
    const errEl = document.getElementById('login-error-msg');
    if (errEl) errEl.innerText = '';
    document.getElementById('login-modal').classList.add('hidden');
    syncMobileModalViewport();
    document.getElementById('top-user-name').innerText = data.username || 'ubuntu';
    const route = parseHashRoute();
    if (route.tab !== 'overview') {
      await switchTab(route.tab, { subtab: route.subtab, skipHashSync: true, replaceHash: true });
      if (authEpoch !== _authEpoch) return;
      fetchOverview();
      startPolling();
    } else {
      fetchOverview();
      fetchRealtimeNet();
      startPolling();
      requestAnimationFrame(renderTrafficChart);
    }
  } else {
    handleAuthRequired(false, { preserveTypedPass: true });
  }
}

function handleAuthRequired(showNotice = false, opts = {}) {
  const now = Date.now();
  const wasAuthed = isAuthed;
  isAuthed = false;
  if (wasAuthed) _authEpoch += 1;
  stopPolling();
  stopAllManagedPolls();
  window.stopVowifiAudio?.();
  window.closeEsimOpModal?.();
  closePasswordModal();
  for (const mid of ['sim-profile-modal', 'sim-flash-modal', 'keepalive-modal', 'esim-op-modal']) {
    const m = document.getElementById(mid);
    if (m) m.classList.add('hidden');
  }
  try {
    const dlg = document.getElementById('backup-preview');
    if (dlg && dlg.open && typeof dlg.close === 'function') dlg.close('cancel');
  } catch (_e) {}
  const modal = document.getElementById('login-modal');
  if (_authPromptActive && modal && !modal.classList.contains('hidden') && (now - _lastAuthPromptAt < 3000 || !wasAuthed)) {
    syncMobileModalViewport();
    return;
  }
  _authPromptActive = true;
  _lastAuthPromptAt = now;
  const passEl = document.getElementById('login-pass');
  if (passEl && !opts.preserveTypedPass) passEl.value = '';
  const errEl = document.getElementById('login-error-msg');
  if (wasAuthed && showNotice) {
    if (errEl) errEl.innerText = '登录会话已失效，请重新登录';
    showToast('登录会话已失效，请重新登录', false);
  } else if (errEl) {
    errEl.innerText = '';
  }
  if (modal) modal.classList.remove('hidden');
  syncMobileModalViewport();
  if (passEl && (!modal || typeof modal.contains !== 'function' || !modal.contains(document.activeElement))) {
    passEl.focus();
  }
}

async function doLogin() {
  const u = document.getElementById('login-user').value.trim();
  const passEl = document.getElementById('login-pass');
  const p = passEl ? passEl.value : '';
  const rem = document.getElementById('login-remember').checked;
  const errEl = document.getElementById('login-error-msg');

  if (errEl) errEl.innerText = '';
  if (!u || !p) {
    if (errEl) errEl.innerText = '请输入账号和密码';
    return;
  }

  return withBusy('btn-login', async () => {
    const loginEpoch = ++_authEpoch;
    const res = await fetchJson('/api/login', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ username: u, password: p, remember: rem })
    }, { skipAuthHandling: true, timeout: 20000 });
    if (loginEpoch !== _authEpoch) return;
    if (res && res.ok) {
      isAuthed = true;
      _authPromptActive = false;
      if (passEl) passEl.value = '';
      if (errEl) errEl.innerText = '';
      document.getElementById('login-modal').classList.add('hidden');
      syncMobileModalViewport();
      document.getElementById('top-user-name').innerText = res.username || u;
      showToast('登录成功，欢迎回来');
      const route = parseHashRoute();
      const targetTab = route.tab !== 'overview' ? route.tab : currentActiveTab;
      const targetSub = route.tab !== 'overview' ? route.subtab : '';
      if (targetTab !== 'overview') {
        await switchTab(targetTab, { subtab: targetSub, skipHashSync: true, replaceHash: true });
        if (loginEpoch !== _authEpoch) return;
        fetchOverview();
        startPolling();
      } else {
        fetchOverview();
        fetchRealtimeNet();
        startPolling();
        requestAnimationFrame(renderTrafficChart);
      }
    } else if (errEl) {
      errEl.innerText = (res && (res.error || res.detail)) || '用户名或密码不正确';
    }
  }, '正在验证凭证...', 'auth.login');
}

async function doLogout() {
  if (!confirm('确定退出当前登录状态？')) return;
  window.stopVowifiAudio?.();
  return withBusy(null, async () => {
    const reqEpoch = _authEpoch;
    const res = await fetchJson('/api/logout', { method: 'POST' }, { skipAuthHandling: true, timeout: 10000 });
    if (reqEpoch !== _authEpoch) return;
    if (!res?.ok && res?.status !== 401) {
      showToast('退出未确认：' + (res?.error || '未收到服务端确认'), false);
      return;
    }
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
  ++_pwdModalSeq;
  _pwdModalOpener = (_lastActionElement && typeof _lastActionElement.focus === 'function')
    ? _lastActionElement
    : (typeof document !== 'undefined' ? (document.activeElement || null) : null);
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
  const modal = document.getElementById('password-modal');
  if (modal) modal.classList.remove('hidden');
  syncMobileModalViewport();
  const pwdOld = document.getElementById('pwd-old');
  if (pwdOld && (!modal || typeof modal.contains !== 'function' || !modal.contains(document.activeElement))) {
    pwdOld.focus();
  }
}

function closePasswordModal() {
  ++_pwdModalSeq;
  const pwdModal = document.getElementById('password-modal');
  const wasOpen = pwdModal && !pwdModal.classList.contains('hidden');
  ['pwd-old', 'pwd-new', 'pwd-confirm'].forEach(id => {
    const el = document.getElementById(id);
    if (el) { el.value = ''; el.type = 'password'; }
  });
  const chk = document.getElementById('pwd-show-plain');
  if (chk) chk.checked = false;
  const errEl = document.getElementById('pwd-error-msg');
  if (errEl) { errEl.innerText = ''; errEl.classList.add('hidden'); }
  pwdModal?.classList.add('hidden');
  syncMobileModalViewport();
  const opener = _pwdModalOpener;
  _pwdModalOpener = null;
  const loginModal = document.getElementById('login-modal');
  if (wasOpen && opener && typeof opener.focus === 'function' && (!loginModal || loginModal.classList.contains('hidden'))) {
    try { opener.focus(); } catch (_e) {}
  }
}

async function submitPasswordChange() {
  const modalSeq = _pwdModalSeq;
  const oldPassword = document.getElementById('pwd-old').value;
  const newPassword = document.getElementById('pwd-new').value;
  const confirmPassword = document.getElementById('pwd-confirm').value;
  const errEl = document.getElementById('pwd-error-msg');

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
    const reqEpoch = _authEpoch;
    const res = await fetchJson('/api/auth/password', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        old_password: oldPassword,
        new_password: newPassword,
        confirm_password: confirmPassword
      })
    }, { skipAuthHandling: true, timeout: 25000 });
    if (reqEpoch !== _authEpoch) return;
    const sameModal = (modalSeq === _pwdModalSeq);
    if (res && res.status === 401) {
      if (sameModal) {
        closePasswordModal();
        handleAuthRequired(true);
        return;
      }
      const st = await fetchJson('/api/auth/status', {}, { skipAuthHandling: true, timeout: 10000 });
      if (reqEpoch !== _authEpoch) return;
      if (st && (st.status === 401 || (st.status === undefined && st.authenticated === false))) {
        handleAuthRequired(true);
      } else if (st && st.status === undefined && st.authenticated === true) {
        showToast('上次修改密码请求未通过验证 (401)', false);
      } else {
        showToast('暂时无法确认登录状态，请稍后重试', false);
      }
      return;
    }
    if (res && res.ok) {
      const loginPassEl = document.getElementById('login-pass');
      if (loginPassEl) loginPassEl.value = '';
      if (sameModal) closePasswordModal();
      showToast(res.msg || '面板与 SSH 系统密码已同步更新');
    } else {
      const errMsg = (res && (res.error || res.detail)) || '修改密码失败';
      if (sameModal) showErr(errMsg);
      else showToast(errMsg, false);
    }
  }, '正在同步修改...', 'auth.password');
}

// =========================================================================
// 轮询调度与按需懒加载 Tab 路由
// =========================================================================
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

let _tabSwitchSeq = 0;

async function switchTab(tabId, opts = {}) {
  const options = (opts && typeof opts === 'object' && !opts.nodeType) ? opts : {};
  const targetTab = VALID_TABS.includes(tabId) ? tabId : 'overview';
  const seq = ++_tabSwitchSeq;
  const authEpoch = _authEpoch;
  const wasAuthed = isAuthed;
  currentActiveTab = targetTab;

  document.querySelectorAll('.tab-panel').forEach(p => p.classList.add('hidden'));
  document.querySelectorAll('.tab-btn').forEach(b => {
    b.classList.remove('nav-tab-active');
    b.classList.add('text-slate-400');
  });

  const activePanel = document.getElementById(`panel-${targetTab}`);
  if (activePanel) activePanel.classList.remove('hidden');

  const activeBtn = document.querySelector(`[data-tab="${targetTab}"]`);
  if (activeBtn) {
    activeBtn.classList.add('nav-tab-active');
    activeBtn.classList.remove('text-slate-400');
    const navWrap = typeof activeBtn.closest === 'function' ? activeBtn.closest('.overflow-x-auto') : null;
    if (navWrap) {
      const targetLeft = Math.max(0, activeBtn.offsetLeft - (navWrap.clientWidth - activeBtn.offsetWidth) / 2);
      const reduce = window.matchMedia?.('(prefers-reduced-motion: reduce)').matches;
      if (typeof navWrap.scrollTo === 'function') {
        try { navWrap.scrollTo({ left: targetLeft, behavior: reduce ? 'auto' : 'smooth' }); } catch (_e) { navWrap.scrollLeft = targetLeft; }
      } else {
        navWrap.scrollLeft = targetLeft;
      }
    }
  }

  if (!options.skipHashSync) {
    let hashSub = options.subtab || '';
    if (!hashSub && targetTab === 'esim') hashSub = window.getActiveEsimSubtab?.() || '';
    if (!hashSub && targetTab === 'vpn') hashSub = window.getActiveVpnSubtab?.() || '';
    if ((targetTab === 'esim' && hashSub === 'euicc') || (targetTab === 'vpn' && hashSub === 'nodes')) {
      hashSub = '';
    }
    syncUrlHash(targetTab, hashSub, !!options.replaceHash);
  }

  if (isAuthed && !document.hidden) {
    _scheduleOverviewPoll(_getOverviewPollIntervalMs());
    if (targetTab === 'overview') {
      fetchRealtimeNet();
      _scheduleNetPoll(1500);
    } else if (netTimer) {
      clearTimeout(netTimer);
      netTimer = null;
    }
  }

  if (targetTab !== 'esim' && typeof window.stopVowifiPolling === 'function') {
    window.stopVowifiPolling();
  }

  if (targetTab === 'overview') {
    requestAnimationFrame(renderTrafficChart);
    return;
  }

  const [panelOk] = await Promise.all([
    ensureTabPanel(targetTab),
    ensureTabModule(targetTab)
  ]);
  if (seq !== _tabSwitchSeq || authEpoch !== _authEpoch || (wasAuthed && !isAuthed) || !panelOk) return;

  if (targetTab === 'network') invokeAction('loadNetworkTab');
  else if (targetTab === 'esim') {
    if (options.subtab) {
      invokeAction('switchEsimSubtab', options.subtab, { skipHashSync: true });
    }
    window.resumeEsimDownload?.();
    invokeAction('loadEsimOverview', false);
    invokeAction('loadVowifiStatus', false);
    invokeAction('loadCommPushConfig');
    invokeAction('loadVowifiMessages', false);
  }
  else if (targetTab === 'sms') invokeAction('loadSmsTab');
  else if (targetTab === 'at') invokeAction('loadAtHistory');
  else if (targetTab === 'traffic') invokeAction('loadTrafficStats');
  else if (targetTab === 'wifi') invokeAction('loadWifiTab');
  else if (targetTab === 'vpn') {
    if (options.subtab) {
      invokeAction('switchVpnSubTab', options.subtab, { skipHashSync: true });
    }
    invokeAction('loadFullVpnData');
  }
  else if (targetTab === 'power') invokeAction('loadPowerTab');
  else if (targetTab === 'system') {
    invokeAction('fetchSysLogs');
    invokeAction('checkBluetoothStatus');
    invokeAction('loadLogStatus');
    invokeAction('loadSysTab');
  }
}

// =========================================================================
// 格式化函数与首页概览 (Overview Dashboard + 实时流量 Canvas)
// =========================================================================
function formatBytes(bytes) {
  const num = Number(bytes);
  if (!Number.isFinite(num) || num <= 0) return '0 B';
  if (num < 1) return num.toFixed(2) + ' B';
  const k = 1024, units = ['B', 'KB', 'MB', 'GB', 'TB'];
  const i = Math.max(0, Math.min(units.length - 1, Math.floor(Math.log(num) / Math.log(k))));
  return (num / Math.pow(k, i)).toFixed(i >= 2 ? 2 : 1) + ' ' + units[i];
}

function formatUptime(seconds) {
  const d = Math.floor(seconds / 86400);
  const h = Math.floor((seconds % 86400) / 3600);
  const m = Math.floor((seconds % 3600) / 60);
  return `${d}天 ${h}小时 ${m}分钟`;
}

let lastRx = 0, lastTx = 0, lastTime = Date.now();
let rxHistory = new Array(25).fill(0);
let txHistory = new Array(25).fill(0);
let _hasRealtimeSample = false;
let _throughputSampleCount = 0;

// Two independent feeds. A successful overview must not mask a failed speed poll.
const overviewSamples = new Map();
function markOverviewSample(feed, ok) {
  const el = document.getElementById('overview-stale');
  if (!el) return;
  const last = ok ? new Date().toLocaleTimeString() : overviewSamples.get(feed)?.last;
  overviewSamples.set(feed, { ok, last });
  const stale = [];
  overviewSamples.forEach((sample, name) => {
    if (!sample.ok) stale.push(name + (sample.last ? '数据已过期，上次成功 ' + sample.last : '暂时不可用'));
  });
  el.textContent = stale.join(' · ');
  el.classList.toggle('hidden', !stale.length);
}

async function fetchOverview(manual = false) {
  while (_overviewInFlight) {
    if (!manual) return;
    await _overviewInFlight;
  }
  if (!isAuthed) return;
  _overviewInFlight = apiCall('overview', manual ? { force: 1 } : { panel: true });
  let data = null;
  try {
    data = await _overviewInFlight;
  } finally {
    _overviewInFlight = null;
  }
  if (!isAuthed) return;
  markOverviewSample('概览', Boolean(data && data.ok));
  if (manual && !(data && data.ok)) showToast('刷新失败，请检查设备连接', false);
  if (data && data.ok) {
    if (data.device) document.getElementById('top-dev-name').innerText = data.device.toUpperCase();
    if (data.hostname) document.getElementById('top-host').innerText = data.hostname;
    const elTopIp = document.getElementById('top-ip');
    if (elTopIp) {
      elTopIp.innerText = data.tailscale_ip || data.mgmt_ip || data.lan_ip || window.location.hostname || '--';
    }

    const rawPanelVer = String(data.panel_version || '').trim();
    if (rawPanelVer) {
      const panelVerText = rawPanelVer.startsWith('v') ? rawPanelVer : `v${rawPanelVer}`;
      for (const vid of ['top-panel-ver', 'upd-panel-ver', 'sys-panel-ver-badge']) {
        const elPv = document.getElementById(vid);
        if (elPv) elPv.innerText = panelVerText;
      }
    }

    const curVer = data.system_version || data.release || '--';
    const elCurVer = document.getElementById('upd-cur-ver');
    if (elCurVer) elCurVer.innerText = curVer;
    if (data.kernel) {
      const elCurKernel = document.getElementById('upd-cur-kernel');
      if (elCurKernel) elCurKernel.innerText = data.kernel.split('-')[0];
    }

    const qos = data.cellular_qos || {};
    const sig = data.signal || qos;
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
        if (!hasSocTemp || thm.level === 'unknown') {
          tBadge.innerText = '未知';
          tBadge.className = 'text-[10px] text-slate-400 font-semibold px-2 py-0.5 bg-slate-800 border border-slate-700 rounded-full whitespace-nowrap shrink-0';
        } else {
          tBadge.innerText = thm.level_text || '正常';
          if (thm.level === 'cool' || thm.level === 'normal') {
            tBadge.className = 'text-[10px] text-emerald-400 font-semibold px-2 py-0.5 bg-emerald-500/15 border border-emerald-500/30 rounded-full whitespace-nowrap shrink-0';
          } else if (thm.level === 'warm') {
            tBadge.className = 'text-[10px] text-amber-400 font-semibold px-2 py-0.5 bg-amber-500/15 border border-amber-500/30 rounded-full whitespace-nowrap shrink-0';
          } else if (thm.level) {
            tBadge.className = 'text-[10px] text-rose-400 font-semibold px-2 py-0.5 bg-rose-500/15 border border-rose-500/30 rounded-full whitespace-nowrap shrink-0 animate-pulse';
          } else {
            tBadge.className = 'text-[10px] text-slate-300 font-semibold px-2 py-0.5 bg-slate-800 border border-slate-700 rounded-full whitespace-nowrap shrink-0';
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
    if (!isAuthed) return;
    markOverviewSample('实时速率', Boolean(res && res.ok));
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
let displayedScale = 8 * 1024;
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

  const currentPeak = Math.max(...rxHistory, ...txHistory, 500);
  const targetScale = Math.max(3.5 * 1024, currentPeak * 1.35);
  displayedScale += (targetScale - displayedScale) * 0.18;

  const badge = document.getElementById('chart-scale-badge');
  if (badge) {
    badge.innerText = `量程: 0 ~ ${formatBytes(displayedScale)}/s (自适应)`;
  }

  const levels = [
    { pct: 0.15, label: formatBytes(displayedScale) + '/s' },
    { pct: 0.50, label: formatBytes(displayedScale * 0.5) + '/s' },
    { pct: 0.80, label: formatBytes(displayedScale * 0.2) + '/s' }
  ];

  levels.forEach(lvl => {
    const y = h * lvl.pct;
    ctx.beginPath();
    ctx.strokeStyle = 'rgba(255, 255, 255, 0.08)';
    ctx.setLineDash([4, 6]);
    ctx.lineWidth = 1;
    ctx.moveTo(0, y);
    ctx.lineTo(w, y);
    ctx.stroke();
    ctx.setLineDash([]);

    ctx.font = '10px monospace';
    ctx.fillStyle = 'rgba(148, 163, 184, 0.8)';
    ctx.textAlign = 'right';
    ctx.fillText(lvl.label, w - 8, y - 4);
  });

  ctx.beginPath();
  ctx.strokeStyle = 'rgba(255, 255, 255, 0.18)';
  ctx.lineWidth = 1.5;
  ctx.moveTo(0, h - 6);
  ctx.lineTo(w, h - 6);
  ctx.stroke();

  function drawSpline(data, strokeColor, fillColor, glowColor) {
    ctx.save();
    const step = w / (data.length - 1);
    const points = data.map((v, i) => ({
      x: i * step,
      y: Math.max(10, Math.min(h - 6, h - (v / displayedScale) * (h - 26) - 6))
    }));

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
    grad.addColorStop(1, 'rgba(0, 0, 0, 0)');
    ctx.fillStyle = grad;
    ctx.fill();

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

  drawSpline(rxHistory, '#22d3ee', 'rgba(34, 211, 238, 0.35)', 'rgba(34, 211, 238, 0.9)');
  drawSpline(txHistory, '#c084fc', 'rgba(192, 132, 252, 0.25)', 'rgba(192, 132, 252, 0.9)');
}

window.addEventListener('resize', () => requestAnimationFrame(renderTrafficChart));

// =========================================================================
// 首屏电池状态徽标渲染与按需懒加载代理桩
// =========================================================================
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

async function loadPowerTab() { return invokeAction('loadPowerTab'); }
async function toggleWifiPower(...a) { return invokeAction('toggleWifiPower', ...a); }
function onWifiBandOrCountryChange(...a) { return invokeAction('onWifiBandOrCountryChange', ...a); }
async function toggleCpuEcoMode(...a) { return invokeAction('toggleCpuEcoMode', ...a); }
async function toggleRpsAccel(...a) { return invokeAction('toggleRpsAccel', ...a); }
async function togglePowerOnCharger(...a) { return invokeAction('togglePowerOnCharger', ...a); }
async function quickSetLedMode(...a) { return invokeAction('quickSetLedMode', ...a); }
async function saveWifiIdlePolicy(...a) { return invokeAction('saveWifiIdlePolicy', ...a); }
async function checkMihomoUpdate(...a) { return invokeAction('checkMihomoUpdate', ...a); }
async function startMihomoUpdate(...a) { return invokeAction('startMihomoUpdate', ...a); }

[
  loadPowerTab,
  toggleWifiPower,
  onWifiBandOrCountryChange,
  toggleCpuEcoMode,
  toggleRpsAccel,
  togglePowerOnCharger,
  quickSetLedMode,
  saveWifiIdlePolicy,
  checkMihomoUpdate,
  startMihomoUpdate
].forEach(fn => { fn._isLazyStub = true; });

// 暴露核心工具给动态加载的原生 ES Modules
Object.assign(window, {
  escapeHtml,
  escapeJs,
  escapeAttr,
  dataArgs,
  registerActions,
  ensureModule,
  ensureTabModule,
  ensureTabPanel,
  parseHashRoute,
  syncUrlHash,
  VALID_TABS,
  invokeAction,
  getGroupIcon,
  countRealGroupNodes,
  applyUiMeta,
  syncGroupSelectOptions,
  fetchJson,
  apiCall,
  withBusy,
  startManagedPoll,
  stopManagedPoll,
  stopAllManagedPolls,
  isManagedPollActive,
  showToast,
  copyToClipboard,
  copyText,
  copySelfText,
  copyElemText,
  syncPercentLabel,
  triggerQrFilePicker,
  doLogin,
  doLogout,
  togglePwdModalVisibility,
  openPasswordModal,
  closePasswordModal,
  submitPasswordChange,
  switchTab,
  formatBytes,
  formatUptime,
  fetchOverview,
  updateThroughput,
  fetchRealtimeNet,
  pollRealtimeNet,
  dropSystemCaches,
  renderTrafficChart,
  renderBatteryStatus
});

registerActions({
  copyToClipboard,
  copyText,
  copySelfText,
  copyElemText,
  syncPercentLabel,
  triggerQrFilePicker,
  doLogin,
  doLogout,
  togglePwdModalVisibility,
  openPasswordModal,
  closePasswordModal,
  submitPasswordChange,
  switchTab,
  fetchOverview,
  dropSystemCaches
});

function initWebUI() {
  initDelegatedEvents();
  checkAuthStatus();
  renderTrafficChart();
}

if (document.readyState === 'loading') {
  window.addEventListener('DOMContentLoaded', initWebUI, { once: true });
} else {
  initWebUI();
}
