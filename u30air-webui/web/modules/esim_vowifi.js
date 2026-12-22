// U30 Air WebUI — eUICC Profile Manager (lpac + Offline jsQR) & Userspace VoWiFi / Unified Inbox Module
// Lazy-loaded native ES module; zero inline event attributes; zero personal strings.

let esimOverviewCache = null;
let esimOverviewReqSeq = 0;
let esimOverviewPendingSlot = null;
let esimSwrTimer = null;
let jsqrLoadPromise = null;

function clearEsimSwrTimer() {
  if (esimSwrTimer) {
    if (typeof clearTimeout === 'function') clearTimeout(esimSwrTimer);
    esimSwrTimer = null;
  }
}

function formatEsimCacheAge(tsSec) {
  const sec = Number(tsSec);
  if (!Number.isFinite(sec) || sec <= 0) return '已缓存';
  const diff = Math.max(0, Math.floor(Date.now() / 1000 - sec));
  if (diff < 60) return '刚刚更新';
  if (diff < 3600) return `${Math.floor(diff / 60)} 分钟前`;
  return `${Math.floor(diff / 3600)} 小时前`;
}

function normalizeEsimSlot(value) {
  if (value === 1 || value === '1') return 1;
  if (value === 2 || value === '2') return 2;
  return null;
}

function getSelectedEsimSlot() {
  const sel = document.getElementById('esim-slot-select');
  return normalizeEsimSlot(sel && sel.value) || 2;
}

function esimStandbyLocked(slot) {
  return normalizeEsimSlot(slot) === 2 && sim2Standby.active;
}

function blockEsimWrite(slot) {
  if (!esimStandbyLocked(slot)) return false;
  showToast('双待运行时 SIM 2 只读。请关闭双待，等下次正常开机后再管理号码。', false);
  return true;
}

function renderEsimStandbyProtection() {
  const locked = esimStandbyLocked(getSelectedEsimSlot());
  const hint = document.getElementById('esim-standby-hint');
  if (hint) {
    hint.classList.toggle('hidden', !isEsimCardSubtab() || !sim2Standby.protected);
    hint.textContent = locked ? '双待运行中，SIM 2 暂停写卡、切号与复位。要管理号码，请先关闭双待，等下次正常开机后再操作。'
      : sim2Standby.active ? '双待保护期间暂停闪切接码。' : '双待已安排在下次开机启用，暂时不能闪切接码。可提前选好 SIM 2 号码，切号后不会自动启动 Wi-Fi 通话。';
  }
  // Preserve independent data-slot locks and pending download checks.
  for (const button of document.querySelectorAll('#panel-esim [data-action="openFlashSwitchModal"], #panel-esim [data-sim2-write]')) {
    const blocked = button.dataset.action === 'openFlashSwitchModal' ? sim2Standby.protected : locked;
    if (blocked && !button.disabled) {
      button.dataset.standbyLock = '1';
      button.disabled = true;
    } else if (!blocked && button.dataset.standbyLock) {
      delete button.dataset.standbyLock;
      button.disabled = false;
    }
  }
  const download = document.getElementById('btn-esim-download');
  if (download && !esimDownloadTask && !download.dataset?.keepBusy) download.disabled = locked;
}

async function jumpToEsimTab(slotNum = 2) {
  const targetSlot = normalizeEsimSlot(slotNum) || 2;
  await switchTab('esim');
  const sel = document.getElementById('esim-slot-select');
  if (sel && sel.value !== String(targetSlot)) {
    sel.value = String(targetSlot);
    loadEsimOverview(false);
  }
}

function onEsimSlotChange() {
  return loadEsimOverview(false);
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

// 仅在「eSIM 工作台 -> 写卡」子标签可见且焦点未在文本框粘贴非空纯文本时，拦截剪贴板二维码截图
document.addEventListener('paste', ev => {
  const panel = document.getElementById('panel-esim');
  if (!panel || panel.classList.contains('hidden')) return;
  const installPanel = document.getElementById('esim-subpanel-install') || document.getElementById('esim-sub-install');
  if (!installPanel || installPanel.classList.contains('hidden')) return;

  const targetEl = (ev.target && ev.target.tagName) ? ev.target : document.activeElement;
  const tag = String(targetEl?.tagName || '').toUpperCase();
  const inTextField = tag === 'INPUT' || tag === 'TEXTAREA' || !!targetEl?.isContentEditable;
  const plainText = ev.clipboardData?.getData?.('text/plain');
  if (inTextField && typeof plainText === 'string' && plainText.trim().length > 0) return;

  const items = ev.clipboardData && ev.clipboardData.items;
  if (!items) return;
  for (let i = 0; i < items.length; i++) {
    if (items[i].type && items[i].type.startsWith('image/')) {
      const blob = items[i].getAsFile();
      if (blob) {
        ev.preventDefault();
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
    const mp = Object.create(null);
    res.items.forEach(it => {
      const key = it?.iccid_masked;
      if (key) mp[key] = key in mp ? null : it;
    });
    vowifiKeepaliveMap = mp;
    if (reRenderOverview && esimOverviewCache && esimOverviewCache.ok) {
      renderEsimOverview(esimOverviewCache);
    }
  }
}

let keepaliveModalTarget = { iccid: '', title: '', iccidMasked: '', phone: '' };

function uniqueEsimMask(profiles, profile) {
  const mask = profile?.iccid_masked;
  return mask && !profile.iccid_ambiguous && profiles.filter(p => p.iccid_masked === mask).length === 1;
}

function openKeepaliveModal(iccid, title, iccidMasked, phone = '') {
  const profList = (esimOverviewCache && Array.isArray(esimOverviewCache.profiles)) ? esimOverviewCache.profiles : [];
  const tail = (iccidMasked || iccid || '').slice(-4);
  const matches = profList.filter(p => iccid ? p.iccid === iccid : iccidMasked && p.iccid_masked === iccidMasked);
  const profile = matches.length === 1 ? matches[0] : null;
  const unique = uniqueEsimMask(profList, profile) && profile.iccid_masked === iccidMasked;
  const cur = (unique && vowifiKeepaliveMap[iccidMasked]) || {};
  const resolvedPhone = String(phone || ((iccid || unique) && profile?.phone) || cur.phone || '').trim();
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
  if (blockEsimWrite(slot)) return;
  if (normalizeEsimSlot(esimOverviewCache?.slot) !== slot) return;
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
    if (slot === getSelectedEsimSlot()) loadEsimOverview(true);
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
  if (blockEsimWrite(slot)) return;
  const reqSeq = esimOverviewReqSeq;
  if (!confirm(`确认软复位待机卡槽 SIM ${slot}（AT+CFUN=0 -> AT+SFUN=2）？仅用于唤醒偶发无响应的副卡，不会影响主卡上网。`)) return;
  return withBusy('btn-esim-sim-reset', async () => {
    clearEsimSwrTimer();
    showToast(`正在复位 SIM ${slot} 待机卡槽...`);
    const res = await apiCall('euicc.sim_reset', { slot });
    if (res && res.ok) {
      showToast(res.msg || `SIM ${slot} 复位完成`);
      if (res.vowifi_auto_started || res.vowifi_quiesced || res.vowifi_restored || slot === 2) {
        loadVowifiStatus(false, true);
      }
      await refreshEsimAfterWrite(slot, res.overview, reqSeq);
      if (typeof window.loadSimOverview === 'function') window.loadSimOverview(false);
    } else {
      showToast((res && res.error) || '复位失败', false);
      if (res?.vowifi_quiesced || res?.vowifi_restored || slot === 2) loadVowifiStatus(false, true);
    }
  }, '⏳ 复位中...', 'euicc.sim_reset');
}

async function loadEsimOverview(force = false, afterDownload = false, quietSwr = false) {
  clearEsimSwrTimer();
  initEsimQrDropzoneEvents();
  const revision = sim2Standby.revision;
  renderEsimStandbyProtection();
  gateEsimForwardConfig();
  const slot = getSelectedEsimSlot();
  if (!quietSwr && esimOverviewPendingSlot !== slot && normalizeEsimSlot(esimOverviewCache?.slot) !== slot) {
    esimOverviewCache = null;
    renderSelectedEsimPhone();
    const title = document.getElementById('esim-hero-active-card');
    if (title) title.innerText = `SIM ${slot}`;
    const chip = document.getElementById('esim-chip-badge');
    if (chip) {
      chip.className = '';
      chip.innerText = '等待读取芯片…';
    }
    const cacheMeta = document.getElementById('esim-cache-meta');
    if (cacheMeta) {
      cacheMeta.innerText = '';
      cacheMeta.textContent = '';
      cacheMeta.classList.add('hidden');
    }
    const count = document.getElementById('esim-tab-prof-count');
    if (count) count.innerText = '--';
    for (const id of ['esim-profiles-list', 'esim-notifs-list']) {
      const list = document.getElementById(id);
      if (list) list.textContent = '⏳ 读取芯片中...';
    }
    const smdp = document.getElementById('esim-default-smdp-input');
    if (smdp) smdp.value = '';
  }
  if (!isEsimCardSubtab()) return;

  const reqSeq = ++esimOverviewReqSeq;
  esimOverviewPendingSlot = slot;
  const btn = document.getElementById('btn-esim-refresh');
  const cacheBtn = document.getElementById('btn-esim-cache-refresh');
  if (force) {
    if (btn) { btn.disabled = true; (document.getElementById('eu-refresh-label') || btn).innerText = '读卡中…'; }
    if (cacheBtn) { cacheBtn.disabled = true; cacheBtn.innerText = '读卡中…'; }
  }
  try {
    loadSimKeepalive(true);
    if (force) loadVowifiStatus(false, true);
    const query = { slot, force: !!force };
    // A failed post-write read must never reset the SIM carrying a live IMS session.
    if (slot === 2 && (afterDownload || esimInstallOnly() || sim2Standby.active)) query.no_reset = true;
    const res = await apiCall('euicc.overview', query);
    if (reqSeq !== esimOverviewReqSeq || slot !== getSelectedEsimSlot()) return;
    if ((res?.ok || res?.slot != null) && normalizeEsimSlot(res.slot) !== slot) return;
    if (res && res.ok) {
      renderEsimOverview(res, revision);
      if (force) showToast(res.partial ? `SIM ${slot} 部分列表读取失败，缓存未更新，请稍后刷新` : `SIM ${slot} eUICC 芯片与缓存已更新`, !res.partial);
    } else {
      esimOverviewCache = null;
      sim2Standby.update(res?.sim2_standby, revision);
      renderEsimStandbyProtection();
      renderEsimErrorState(slot, (res && res.error) || '当前卡槽未检测到 eUICC 白卡芯片', !!res?.can_reset);
      if (force) showToast((res && res.error) || '未检测到 eUICC 芯片', false);
    }
  } finally {
    if (reqSeq === esimOverviewReqSeq) finishEsimOverviewRead();
  }
}

function finishEsimOverviewRead() {
  esimOverviewPendingSlot = null;
  const btn = document.getElementById('btn-esim-refresh');
  if (btn) { btn.disabled = false; (document.getElementById('eu-refresh-label') || btn).innerText = '刷新芯片'; }
  const cacheBtn = document.getElementById('btn-esim-cache-refresh');
  if (cacheBtn) { cacheBtn.disabled = false; cacheBtn.innerText = '更新芯片缓存'; }
}

function refreshEsimAfterWrite(slot, overview, reqSeq) {
  const targetSlot = normalizeEsimSlot(slot);
  if (!targetSlot) return Promise.resolve();
  if (targetSlot !== getSelectedEsimSlot()) {
    if (normalizeEsimSlot(esimOverviewCache?.slot) === targetSlot) esimOverviewCache = null;
    return Promise.resolve();
  }
  if (overview?.ok && normalizeEsimSlot(overview.slot) === targetSlot) {
    ++esimOverviewReqSeq;
    finishEsimOverviewRead();
    renderEsimOverview(overview);
    return Promise.resolve();
  }
  if (normalizeEsimSlot(esimOverviewCache?.slot) === targetSlot) esimOverviewCache = null;
  if (!isEsimCardSubtab()) return Promise.resolve();
  return loadEsimOverview(true);
}

function renderEsimErrorState(slot, errMsg, canReset = false) {
  clearEsimSwrTimer();
  slot = normalizeEsimSlot(slot);
  if (!slot) return;
  const badge = document.getElementById('esim-chip-badge');
  if (badge) {
    badge.innerText = `SIM ${slot} 未检出 eUICC`;
    badge.className = 'px-2.5 py-0.5 rounded-full text-[11px] font-mono bg-rose-500/15 text-rose-300 border border-rose-500/30';
  }
  const cacheMeta = document.getElementById('esim-cache-meta');
  if (cacheMeta) {
    cacheMeta.innerText = '';
    cacheMeta.textContent = '';
    cacheMeta.classList.add('hidden');
  }
  const eidEl = document.getElementById('esim-eid-text');
  if (eidEl) eidEl.innerText = '未检测到 ISD-R 容器';
  const notifs = document.getElementById('esim-notifs-list');
  if (notifs) notifs.textContent = `SIM ${slot} 芯片读取失败，无法获取通知回执`;
  const notifBadge = document.getElementById('esim-notif-badge');
  if (notifBadge) {
    notifBadge.innerText = '读取失败';
    notifBadge.className = 'px-2 py-0.5 rounded-full text-[10px] font-mono bg-slate-800 text-slate-400 border border-slate-700';
  }
  for (const id of ['esim-tab-notif-badge', 'nav-esim-count', 'esim-hero-msisdn']) {
    const el = document.getElementById(id);
    if (el) { el.textContent = ''; el.classList.add('hidden'); }
  }
  for (const id of ['esim-cert-sub', 'esim-free-kb', 'esim-tier-hint', 'esim-prof-count', 'esim-tab-prof-count',
                    'esim-active-prof-hint', 'esim-hero-active-card', 'esim-sas-text', 'esim-svn-text']) {
    const el = document.getElementById(id);
    if (el) el.innerText = '--';
  }
  const bar = document.getElementById('esim-cap-bar');
  if (bar) bar.style.width = '0%';
  const smdp = document.getElementById('esim-default-smdp-input');
  if (smdp) smdp.value = '';
  const listEl = document.getElementById('esim-profiles-list');
  if (listEl) {
    const resetHtml = (canReset && slot === 2 && !esimStandbyLocked(slot))
      ? `<div class="pt-2"><button type="button" data-sim2-write data-action="resetStandbyEsimSlot" class="px-3 py-1.5 rounded-xl bg-slate-800 hover:bg-amber-950/60 text-amber-300 border border-slate-700 text-xs font-semibold transition">复位待机副卡（不影响主卡上网）</button></div>`
      : '';
    listEl.innerHTML = `
      <div class="p-6 rounded-2xl bg-rose-950/20 border border-rose-500/30 text-center space-y-2">
        <div class="text-rose-300 font-bold text-sm">⚠️ SIM ${slot} 当前不可管理 eSIM</div>
        <div class="text-slate-400 text-xs font-mono">${escapeHtml(errMsg)}</div>
        <div class="text-[11px] text-slate-500">请确认已在上方下拉框选择插有小白卡 / 9eSIM / ESTK 的卡槽（默认为改装后的 SIM 2）。</div>
        ${resetHtml}
      </div>
    `;
  }
}

const VOWIFI_CONNECTING_STATES = new Set(['starting', 'entitlement_check', 'probing', 'ike_connecting', 'ims_registering', 'backoff_wait']);
const VOWIFI_ERROR_STATES = new Set(['profile_blocked', 'error']);

function parseOptionalVowifiMask(val) {
  if (val === undefined || val === '') return { ok: true, mask: '' };
  if (typeof val !== 'string') return { ok: false, mask: '' };
  const mask = val.trim();
  return (mask && mask === val) ? { ok: true, mask } : { ok: false, mask: '' };
}

function isDisplayableVowifiEntry(entry) {
  if (!entry || (entry.state !== undefined && typeof entry.state !== 'string')) return false;
  const state = entry.state || '';
  if (state !== state.trim()) return false;
  if (isImsRegistered(entry)) return true;
  return VOWIFI_CONNECTING_STATES.has(state) || VOWIFI_ERROR_STATES.has(state);
}

function matchProfileVowifiState(p, profiles, slot) {
  if (vowifiStopped) return null;
  const st = vowifiLastStatusObj || {};
  const rawLid = p?.line_id;
  const hasLidProp = rawLid !== undefined && rawLid !== '';
  const hasValidLid = isVowifiLineID(rawLid);
  if (hasLidProp && !hasValidLid) return null;
  if (hasValidLid && (!Array.isArray(profiles) || profiles.filter(x => x?.line_id === rawLid).length !== 1)) return null;
  const pMask = parseOptionalVowifiMask(p?.iccid_masked);
  if (!pMask.ok) return null;

  const cfgMulti = vowifiLastConfigObj.multi_enabled;
  if (cfgMulti !== undefined && typeof cfgMulti !== 'boolean') return null;
  if (st.lines !== undefined && !Array.isArray(st.lines)) return null;

  const rawLines = Array.isArray(st.lines) ? st.lines : [];
  if (rawLines.length > 0) {
    const multiSlot = normalizeEsimSlot(st.slot) || normalizeEsimSlot(vowifiLastConfigObj.slot);
    if (slot !== 2 || multiSlot !== 2 || !hasValidLid) return null;
    const matchingLines = vowifiLines().filter(l => l.line_id === rawLid);
    if (matchingLines.length !== 1) return null;
    const line = matchingLines[0];
    if (!isDisplayableVowifiEntry(line)) return null;
    const lMask = parseOptionalVowifiMask(line.iccid_masked);
    if (!lMask.ok || (lMask.mask && pMask.mask !== lMask.mask)) return null;
    return line;
  }

  const stSlot = normalizeEsimSlot(st.slot) || normalizeEsimSlot(vowifiLastConfigObj.slot);
  if (stSlot !== slot || cfgMulti === true || !isDisplayableVowifiEntry(st)) return null;

  const stMask = parseOptionalVowifiMask(st.iccid_masked);
  if (!stMask.ok) return null;

  const stRawLid = st.line_id;
  if (stRawLid !== undefined && stRawLid !== '') {
    if (!isVowifiLineID(stRawLid) || !hasValidLid || rawLid !== stRawLid) return null;
    return (!stMask.mask || pMask.mask === stMask.mask) ? st : null;
  }
  if (stMask.mask) {
    const matched = pMask.mask === stMask.mask && uniqueEsimMask(profiles, p) && (slot !== 2 || !isVowifiMaskAmbiguous(pMask.mask));
    return matched ? st : null;
  }
  const enabledCount = Array.isArray(profiles) ? profiles.filter(x => x?.enabled === true).length : 0;
  const earlyState = st.state || '';
  if (p?.enabled === true && enabledCount === 1 && (isImsRegistered(st) || VOWIFI_CONNECTING_STATES.has(earlyState))) {
    return st;
  }
  return null;
}

function renderProfileVowifiBadge(p, profiles, slot) {
  const hit = matchProfileVowifiState(p, profiles, slot);
  if (!hit) return '';
  const state = typeof hit.state === 'string' ? hit.state : '';
  const stateLabel = typeof hit.state_label === 'string' ? hit.state_label : '';
  const routeMode = typeof hit.route_mode === 'string' ? hit.route_mode : '';
  const reg = isImsRegistered(hit);
  let text = '';
  let cls = '';
  let detail = '';
  if (reg) {
    text = 'Wi-Fi Calling';
    cls = 'bg-emerald-500/20 hover:bg-emerald-500/30 text-emerald-300 border-emerald-500/40 font-semibold';
    detail = [stateLabel || '已注册', routeMode ? '路由 ' + routeMode : ''].filter(Boolean).join(' · ');
  } else if (state === 'profile_blocked' || state === 'error') {
    text = state === 'profile_blocked' ? 'Wi-Fi Calling 受阻' : 'Wi-Fi Calling 异常';
    cls = 'bg-rose-500/15 hover:bg-rose-500/25 text-rose-300 border-rose-500/35';
    detail = stateLabel || state;
  } else {
    text = state === 'backoff_wait' ? 'Wi-Fi Calling 重连中' : 'Wi-Fi Calling 连接中';
    cls = 'bg-amber-500/15 hover:bg-amber-500/25 text-amber-300 border-amber-500/35';
    detail = stateLabel || state || '连接中';
  }
  return `<button type="button" data-action="switchEsimSubtab" ${dataArgs('vowifi')} class="px-1.5 py-0.5 rounded text-[10px] font-mono border transition ${cls}" title="${escapeHtml(`Wi-Fi Calling ${detail}（点击查看通话状态）`)}">${escapeHtml(text)}</button>`;
}

function isMultiLineVowifiActive(slot) {
  if (vowifiStopped || slot !== 2) return false;
  const st = vowifiLastStatusObj || {};
  const rawLines = Array.isArray(st.lines) ? st.lines : [];
  if (rawLines.length === 0) return false;
  const multiSlot = normalizeEsimSlot(st.slot) || normalizeEsimSlot(vowifiLastConfigObj.slot);
  return multiSlot === 2;
}

function findMultiLineEntry(p, profiles, slot) {
  if (!isMultiLineVowifiActive(slot)) return null;
  const rawLid = p?.line_id;
  if (!isVowifiLineID(rawLid)) return null;
  if (!Array.isArray(profiles) || profiles.filter(x => x?.line_id === rawLid).length !== 1) return null;
  const pMask = parseOptionalVowifiMask(p?.iccid_masked);
  if (!pMask.ok) return null;
  const matchingLines = vowifiLines().filter(l => l.line_id === rawLid);
  if (matchingLines.length !== 1) return null;
  const line = matchingLines[0];
  const lMask = parseOptionalVowifiMask(line.iccid_masked);
  if (!lMask.ok || (lMask.mask && pMask.mask !== lMask.mask)) return null;
  return line;
}

function renderProfileChipStateBadge(p, profiles, slot, wfcHit, dataSlot) {
  const isEn = !!p.enabled;
  const multiLine = findMultiLineEntry(p, profiles, slot);
  if (multiLine) {
    if (wfcHit && isImsRegistered(wfcHit)) {
      return isEn
        ? '<span class="eu-active" title="多号码待机已注册在线；单张实体 eUICC 芯片同一时刻只能选中 1 个配置，当前芯片停留在此卡，各路通过独立隧道同时在线">在线 · 芯片当前</span>'
        : '<span class="eu-active" title="多号码待机已注册在线；芯片当前停留在其他号码，此卡通过独立 VoWiFi 隧道保持同时在线，仅鉴权时静默借卡">多号在线</span>';
    }
    return isEn
      ? '<span class="eu-active" title="已加入多号码待机；eUICC 芯片当前停留在此卡">芯片当前</span>'
      : '<span class="eu-note" title="已加入多号码待机，当前未占用芯片槽位，正等待或连接独立 VoWiFi 隧道">多号待机</span>';
  }
  if (isEn) {
    const tip = (!dataSlot && !sim2Standby.protected && !wfcHit)
      ? 'eUICC 芯片当前已选中此号（未开启蜂窝待机与 Wi-Fi 通话，处于离线待命）'
      : 'eUICC 芯片当前已启用此号';
    return `<span class="eu-active" title="${escapeHtml(tip)}">已启用</span>`;
  }
  return '<span class="eu-note">已停用</span>';
}

function renderEsimOverview(res, revision = sim2Standby.revision) {
  const slot = normalizeEsimSlot(res?.slot);
  if (!res?.ok || slot !== getSelectedEsimSlot()) return;
  if (res !== esimOverviewCache) {
    sim2Standby.update(res.sim2_standby, revision);
    if (res.download_proxies === undefined && normalizeEsimSlot(esimOverviewCache?.slot) === slot && Array.isArray(esimOverviewCache?.download_proxies)) {
      res = { ...res, download_proxies: esimOverviewCache.download_proxies };
    }
  }
  const activeSlot = normalizeEsimSlot(res.active_data_slot);
  const dataSlot = slot === activeSlot;
  esimOverviewCache = res;
  renderEsimDownloadProxies();
  const chip = res.chip || {};
  const cap = chip.capacity || {};
  const profiles = Array.isArray(res.profiles) ? res.profiles : [];
  const notifs = Array.isArray(res.notifications) ? res.notifications : [];
  const profilesKnown = res.profiles_ok !== false && Array.isArray(res.profiles);
  const notificationsKnown = res.notifications_ok !== false && Array.isArray(res.notifications);
  const profileCount = profilesKnown ? String(profiles.length) : '--';

  const badge = document.getElementById('esim-chip-badge');
  if (badge) {
    badge.innerText = `SIM ${slot} 已就绪`;
    badge.className = 'px-2.5 py-0.5 rounded-full text-[11px] font-mono bg-emerald-500/15 text-emerald-300 border border-emerald-500/30';
  }
  const cacheMeta = document.getElementById('esim-cache-meta');
  clearEsimSwrTimer();
  if (res.cached === true) {
    if (cacheMeta) cacheMeta.classList.remove('hidden');
    if (res.refreshing === true) {
      if (cacheMeta) {
        cacheMeta.innerText = '缓存 · 后台同步中…';
        cacheMeta.title = '已秒开上次芯片缓存，后台正在静默重读物理芯片';
      }
      if (typeof setTimeout === 'function') {
        esimSwrTimer = setTimeout(() => {
          esimSwrTimer = null;
          if (isEsimWorkspaceVisible() && isEsimCardSubtab() && getSelectedEsimSlot() === slot && !esimOverviewPendingSlot) {
            return loadEsimOverview(false, false, true);
          }
        }, 4200);
      }
    } else if (cacheMeta) {
      cacheMeta.innerText = res.cached_at ? `缓存 · ${formatEsimCacheAge(res.cached_at)}` : '芯片缓存';
      cacheMeta.title = '当前展示芯片快照缓存，点击「刷新芯片」或「更新芯片缓存」可手动重读物理芯片';
    }
  } else if (res.cached === false) {
    if (cacheMeta) {
      cacheMeta.classList.remove('hidden');
      cacheMeta.innerText = '实时读卡 · 刚刚';
      cacheMeta.title = '刚刚从物理 eUICC 芯片实时读取并已写入缓存';
    }
  } else if (cacheMeta) {
    cacheMeta.innerText = '';
    cacheMeta.textContent = '';
    cacheMeta.classList.add('hidden');
  }

  const navCnt = document.getElementById('nav-esim-count');
  if (navCnt) {
    navCnt.innerText = profileCount;
    navCnt.classList.toggle('hidden', !profilesKnown);
  }

  if (document.getElementById('esim-eid-text')) {
    document.getElementById('esim-eid-text').innerText = chip.eid || '--';
  }
  if (document.getElementById('esim-cert-sub')) {
    document.getElementById('esim-cert-sub').innerText = `GSMA 根证书: ${chip.ci_count || 1} 组 · 主网流量卡: SIM ${activeSlot || 1}`;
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
    document.getElementById('esim-prof-count').innerText = profileCount;
  }
  if (document.getElementById('esim-tab-prof-count')) {
    document.getElementById('esim-tab-prof-count').innerText = profileCount;
  }
  const enabled = profiles.filter(p => p.enabled);
  const activeProfName = !profilesKnown ? '号码状态未知' : enabled.length
    ? enabled.map(p => p.nickname || p.provider || p.iccid_masked).join('、')
    : (profiles.length ? '全部停用' : '暂无号码');
  if (document.getElementById('esim-active-prof-hint')) {
    document.getElementById('esim-active-prof-hint').innerText = !profilesKnown ? '号码列表读取失败' : enabled.length
      ? `当前启用: ${activeProfName}`
      : (profiles.length ? '当前全部处于停用状态' : '全新空卡 (出厂占位态)');
  }
  const heroCardEl = document.getElementById('esim-hero-active-card');
  if (heroCardEl) {
    heroCardEl.innerText = profilesKnown && enabled.length
      ? activeProfName
      : `SIM ${slot}: ${activeProfName}`;
  }
  renderSelectedEsimPhone();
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
  if (res.download && acceptEsimOverviewDownload(res.download)) {
    renderEsimDownloadBanner(res.download);
    if (res.download.running) startEsimDownloadPolling();
    else if (document.getElementById('btn-esim-download')?.dataset?.keepBusy === '1' && !isManagedPollActive('euicc_download')) _releaseEsimDownloadBtn();
  }

  // 渲染号码列表
  const listEl = document.getElementById('esim-profiles-list');
  if (listEl) {
    if (!profilesKnown) {
      listEl.textContent = `SIM ${slot} 号码列表读取失败，无法确认当前号码，请稍后刷新。`;
    } else if (!profiles.length) {
      listEl.textContent = `SIM ${slot} 中暂无号码，可从「写卡」添加。`;
    } else {
      listEl.innerHTML = profiles.map(p => {
        const isEn = !!p.enabled;
        const reg = p.region || { flag: '🌍', name: '海外' };
        const title = p.nickname || p.provider || p.profile_name || 'eSIM Profile';
        const subTitle = p.nickname ? `${p.provider || ''} · ${p.profile_name || ''}` : (p.profile_name || '');
        const rawLid = String(p.line_id || '').trim();
        const hasValidLid = isVowifiLineID(rawLid);
        const hasMalformedLid = Boolean(rawLid) && !hasValidLid;
        const unique = uniqueEsimMask(profiles, p);
        const maskSafe = !hasMalformedLid && !hasValidLid && Boolean(p.iccid_masked) && unique && (slot !== 2 || !isVowifiMaskAmbiguous(p.iccid_masked));
        const maskPol = maskSafe ? vowifiPoliciesCache?.[p.iccid_masked] : null;
        const pol = (hasValidLid && Object.values(vowifiPoliciesCache || {}).find(v => v?.line_id === rawLid))
          || (maskPol && !String(maskPol.line_id || '').trim() ? maskPol : null);
        const routesCache = (window.commCardRoutesCache && typeof window.commCardRoutesCache === 'object') ? window.commCardRoutesCache : {};
        const maskRouteMatches = maskSafe ? Object.values(routesCache).filter(v => v?.iccid_masked === p.iccid_masked && !String(v?.line_id || '').trim()) : [];
        const cardRoute = (hasValidLid && routesCache[rawLid])
          || (hasValidLid && Object.values(routesCache).find(v => v?.line_id === rawLid || v?.card_id === rawLid))
          || (maskRouteMatches.length === 1 ? maskRouteMatches[0] : null);
        const canOpenVo = hasValidLid || maskSafe;
        const wfcHit = matchProfileVowifiState(p, profiles, slot);
        const wfcBadge = renderProfileVowifiBadge(p, profiles, slot);
        const chipStateBadge = renderProfileChipStateBadge(p, profiles, slot, wfcHit, dataSlot);
        const polBadge = pol
          ? `<button type="button" data-action="openCardVowifiConfig" ${dataArgs(rawLid, p.iccid_masked || '', title)} ${canOpenVo ? '' : 'disabled'} class="px-1.5 py-0.5 rounded text-[10px] font-mono bg-purple-500/15 hover:bg-purple-500/25 text-purple-300 border border-purple-500/30 transition" title="${escapeHtml(`查看或调整此卡 VoWiFi 配置（切卡自启：${pol.auto_start_on_switch ? '已开启' : '未开启'}）`)}">${escapeHtml((pol.preset || 'VoWiFi') + (pol.auto_start_on_switch ? ' · 自启' : ''))}</button>`
          : '';
        const fwdChannels = cardRoute && cardRoute.active
          ? [cardRoute.tg_configured ? 'TG' : '', cardRoute.webhook_configured ? 'WH' : ''].filter(Boolean).join('+')
          : '';
        const fwdBadge = cardRoute && cardRoute.active
          ? `<button type="button" data-action="openCardForwardConfig" ${dataArgs(rawLid, p.iccid_masked || '', title)} ${canOpenVo ? '' : 'disabled'} class="px-1.5 py-0.5 rounded text-[10px] font-mono bg-sky-500/15 hover:bg-sky-500/25 text-sky-300 border border-sky-500/30 transition" title="此卡已启用独立转发通道（点击配置）">${escapeHtml(`独立转发${fwdChannels ? ' · ' + fwdChannels : ''}`)}</button>`
          : '';
        const ka = unique && vowifiKeepaliveMap[p.iccid_masked];
        let kaBadge = '';
        if (ka && ka.enabled) {
          const kaCls = ka.days_left <= 3
            ? 'bg-rose-500/15 text-rose-300 border-rose-500/35'
            : (ka.days_left <= 15 ? 'bg-amber-500/15 text-amber-300 border-amber-500/35' : 'bg-emerald-500/15 text-emerald-300 border-emerald-500/30');
          const kaTxt = ka.days_left <= 0 ? `保号已到期 ${Math.abs(ka.days_left)}天` : `保号剩 ${ka.days_left}天`;
          kaBadge = `<button type="button" data-action="openKeepaliveModal" ${dataArgs(p.iccid, title, p.iccid_masked, p.phone || '')} class="px-1.5 py-0.5 rounded text-[10px] font-mono border ${kaCls}" title="到期日: ${escapeHtml(ka.due_date || '')}（点击修改）">${escapeHtml(kaTxt)}</button>`;
        }
        const phoneStr = String(p.phone || '').trim();
        const phoneBadge = phoneStr
          ? `<button data-action="copyToClipboard" ${dataArgs(phoneStr, 'eSIM 号码')} class="eu-number" title="复制本机号码">${escapeHtml(phoneStr)}</button>`
          : `<button data-action="promptEsimPhone" ${dataArgs(p.iccid, '', title, slot)} class="eu-number">补录号码</button>`;
        const iccidTail = escapeHtml((p.iccid_masked || p.iccid || '').slice(-4) || '--');
        return `
          <div class="eu-profile">
            <div class="eu-row">
              <div>
                <div class="eu-inline">
                  <strong>${escapeHtml(title)}</strong>
                  ${chipStateBadge}
                  ${wfcBadge}
                  ${kaBadge}
                  ${polBadge}
                  ${fwdBadge}
                </div>
                <div class="eu-inline eu-note">
                  ${phoneBadge}
                  <span>${escapeHtml(reg.name || '')}</span>
                  ${subTitle ? `<span>${escapeHtml(subTitle)}</span>` : ''}
                  <button data-action="copyToClipboard" ${dataArgs(p.iccid, 'eSIM ICCID')} title="复制完整 ICCID">ICCID …${iccidTail}</button>
                </div>
              </div>
              <div class="eu-inline">
                <button type="button" data-action="openCardVowifiConfig" ${dataArgs(rawLid, p.iccid_masked || '', title)} ${canOpenVo ? '' : 'disabled title="缺少唯一卡片标识或存在同掩码卡片，请刷新 SIM 2 号码"'} class="eu-action">VoWiFi 配置</button>
                <button type="button" data-action="openCardForwardConfig" ${dataArgs(rawLid, p.iccid_masked || '', title)} ${canOpenVo ? '' : 'disabled title="缺少唯一卡片标识或存在同掩码卡片，请刷新 SIM 2 号码"'} class="eu-action">${cardRoute && cardRoute.active ? '独立转发' : '转发设置'}</button>
                <button data-action="openCardInbox" ${dataArgs(p.iccid_masked || title, rawLid)} class="eu-action">查看短信</button>
                ${isEn ? `${activeSlot && !dataSlot ? `
                  <button data-action="openFlashSwitchModal" ${dataArgs(slot)} class="eu-action">闪切收码</button>
                ` : ''}
                  <button data-sim2-write data-action="toggleEsimProfile" ${dataArgs(p.iccid, p.isdp_aid || '', 'disable', slot, chip.eid || '')} ${dataSlot ? 'disabled' : ''} class="eu-action">停用</button>
                ` : `
                  <button data-sim2-write data-action="toggleEsimProfile" ${dataArgs(p.iccid, p.isdp_aid || '', 'enable', slot, chip.eid || '')} ${dataSlot ? 'disabled' : ''} class="eu-action">启用此号</button>
                `}
              </div>
            </div>
            ${dataSlot ? `<div class="text-xs text-amber-300">SIM ${slot} 正在上网，${isEn ? '停用或删除此号' : '启用此号'}前请先切换到另一张卡上网。</div>` : ''}
            <details class="eu-more">
              <summary>管理号码</summary>
              <div class="eu-inline">
                <button data-sim2-write data-action="promptEsimNickname" ${dataArgs(p.iccid, p.nickname || '', slot)} class="eu-action">修改备注</button>
                <button data-action="promptEsimPhone" ${dataArgs(p.iccid, p.phone || '', title, slot)} class="eu-action">修改号码</button>
                <button data-action="openKeepaliveModal" ${dataArgs(p.iccid, title, p.iccid_masked, p.phone || '')} class="eu-action">保号设置</button>
                ${ka ? `<button data-action="touchSimKeepalive" ${dataArgs(p.iccid_masked, title)} class="eu-action">保号打卡</button>` : ''}
                <button data-sim2-write data-action="confirmDeleteEsimProfile" ${dataArgs(p.iccid, p.isdp_aid || '', title, isEn, slot, chip.eid || '')} ${dataSlot && isEn ? 'disabled' : ''} class="eu-action eu-danger">删除</button>
              </div>
            </details>
          </div>
        `;
      }).join('');
    }
  }

  const tabNotifBadge = document.getElementById('esim-tab-notif-badge');
  if (tabNotifBadge) {
    tabNotifBadge.classList.toggle('hidden', !notificationsKnown || notifs.length <= 0);
    tabNotifBadge.innerText = notificationsKnown ? String(notifs.length) : '--';
  }

  // 渲染通知队列
  const nBadge = document.getElementById('esim-notif-badge');
  if (nBadge) {
    nBadge.innerText = notificationsKnown ? `${notifs.length} 条待处理` : '读取失败';
    nBadge.className = notifs.length > 0
      ? 'px-2 py-0.5 rounded-full text-[10px] font-mono bg-amber-500/20 text-amber-300 border border-amber-500/40 font-bold'
      : 'px-2 py-0.5 rounded-full text-[10px] font-mono bg-slate-800 text-slate-400 border border-slate-700';
  }
  const nList = document.getElementById('esim-notifs-list');
  if (nList) {
    if (!notificationsKnown) {
      nList.textContent = `SIM ${slot} 回执列表读取失败，请稍后刷新。`;
    } else if (!notifs.length) {
      nList.innerHTML = '<div class="text-slate-500 text-center py-2">当前芯片无积压通知回执</div>';
    } else {
      nList.innerHTML = notifs.map(n => {
        const seqNum = Number.isInteger(Number(n.seq)) ? Number(n.seq) : 0;
        const tail = String(n.iccid_masked || '').slice(-4);
        const mp = profilesKnown && n.iccid && profiles.find(px => px.iccid === n.iccid);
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
            <button type="button" data-sim2-write data-action="processEsimNotifications" ${dataArgs(seqNum, slot, chip.eid || '')} class="px-2 py-1 rounded-lg bg-cyan-600/20 hover:bg-cyan-600/30 text-cyan-300 border border-cyan-500/30 text-[11px]">上报</button>
            <button type="button" data-sim2-write data-action="removeEsimNotifications" ${dataArgs(seqNum, slot, chip.eid || '')} class="px-2 py-1 rounded-lg bg-slate-800 hover:bg-rose-950 text-slate-400 hover:text-rose-300 border border-slate-700 text-[11px]">移除</button>
          </div>
        </div>
      `;
      }).join('');
    }
  }
  renderEsimStandbyProtection();
}

function renderEsimDownloadBanner(dl) {
  const banner = document.getElementById('esim-dl-banner');
  if (!banner || !dl) return;
  const recentDone = !dl.running && dl.phase !== 'checked' && (dl.needs_confirmation || (dl.finished_at && Date.now() / 1000 - dl.finished_at < 25));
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
  } else if (dl.needs_confirmation) {
    banner.className = 'p-4 rounded-2xl bg-rose-950/35 border border-rose-500/40 space-y-2.5 text-xs';
    if (dot) dot.className = 'w-2.5 h-2.5 rounded-full bg-rose-400 shrink-0';
    if (titleEl) titleEl.innerText = '写卡结果待核实，请先刷新号码和回执，勿重复提交激活码';
  } else if (dl.ok) {
    banner.className = 'p-4 rounded-2xl bg-emerald-950/35 border border-emerald-500/40 space-y-2.5 text-xs';
    if (dot) dot.className = 'w-2.5 h-2.5 rounded-full bg-emerald-400 shrink-0';
    if (titleEl) titleEl.innerText = dl.warning ? '⚠️ 已写入，请核对后续操作' : '✅ eSIM 下载写入完成！';
  } else {
    banner.className = 'p-4 rounded-2xl bg-rose-950/35 border border-rose-500/40 space-y-2.5 text-xs';
    if (dot) dot.className = 'w-2.5 h-2.5 rounded-full bg-rose-400 shrink-0';
    if (titleEl) titleEl.innerText = '❌ eSIM 下载写入未成功';
  }
  if (msgEl) msgEl.innerText = dl.msg || dl.error || '';
  if (apduEl) apduEl.innerText = `${dl.apdu_count || 0} 帧 APDU`;
  if (elapEl) elapEl.innerText = `${dl.elapsed_s || 0}s`;
  if (logsEl && Array.isArray(dl.logs)) {
    const atBottom = logsEl.scrollTop + logsEl.clientHeight >= logsEl.scrollHeight - 24;
    logsEl.innerHTML = dl.logs.map(l => `<div class="break-all">${escapeHtml(l)}</div>`).join('');
    if (atBottom) logsEl.scrollTop = logsEl.scrollHeight;
  }
}

// 仅保存卡槽和随机操作编号。激活码、确认码、EID 都不进入浏览器存储。
const esimDownloadKey = 'euicc.pendingDownload';
const esimDownloadLabel = document.getElementById('btn-esim-download')?.innerText || '下载并写入 eSIM';
let esimDownloadTask = null;
let esimDownloadSeq = 0;
try {
  const saved = JSON.parse(window.sessionStorage.getItem(esimDownloadKey));
  if (/^[a-f0-9]{32}$/.test(saved?.operation_id) && normalizeEsimSlot(saved.slot)) {
    esimDownloadTask = { operation_id: saved.operation_id, slot: normalizeEsimSlot(saved.slot) };
  }
} catch (_) { /* 浏览器禁用会话存储时仅在本页跟踪。 */ }

function trackEsimDownload(task) {
  ++esimDownloadSeq;
  esimDownloadTask = task;
  try {
    if (task?.operation_id) {
      const { operation_id, slot } = task;
      window.sessionStorage.setItem(esimDownloadKey, JSON.stringify({ operation_id, slot }));
    } else {
      window.sessionStorage.removeItem(esimDownloadKey);
    }
  } catch (_) {}
}

function matchesEsimDownload(task, dl) {
  return normalizeEsimSlot(dl?.slot) === task.slot && (dl?.operation_id || '') === task.operation_id;
}

function acceptEsimOverviewDownload(dl) {
  // 概览携带的是设备全局最近任务。已有跟踪时只信任对应任务的轮询结果。
  if (esimDownloadTask) return !!(esimDownloadTask.uncertain && dl.compared && matchesEsimDownload(esimDownloadTask, dl));
  const slot = normalizeEsimSlot(dl.slot);
  if (slot && dl.needs_confirmation && dl.operation_id && !dl.running && slot === getSelectedEsimSlot()) {
    markEsimDownloadUncertain({ slot, operation_id: dl.operation_id }, dl);
    return true;
  }
  if (!dl.running) return !slot || slot === getSelectedEsimSlot();
  if (!slot || (dl.operation_id && !/^[a-f0-9]{32}$/.test(dl.operation_id))) return false;
  trackEsimDownload({ slot, operation_id: dl.operation_id || '' });
  return true;
}

function _releaseEsimDownloadBtn() {
  const btn = document.getElementById('btn-esim-download');
  if (btn) {
    delete btn.dataset.keepBusy;
    btn.disabled = !esimDownloadTask && esimStandbyLocked(getSelectedEsimSlot());
    btn.classList.remove('opacity-60', 'cursor-not-allowed');
    btn.innerText = esimDownloadTask?.uncertain ? `核对 SIM ${esimDownloadTask.slot} 写卡结果` : esimDownloadLabel;
  }
}

function markEsimDownloadUncertain(task, dl = {}) {
  if (task) {
    task.uncertain = true;
    if (dl.needs_confirmation && dl.operation_id) task.confirmable = true;
    if (!esimDownloadTask) trackEsimDownload(task);
    delete task.form;
  }
  renderEsimDownloadBanner({
    ...dl, running: false, needs_confirmation: true, logs: dl.logs || [],
    msg: dl.msg || dl.error || `请刷新 SIM ${task?.slot || getSelectedEsimSlot()} 的号码与回执，核实前勿重复提交激活码。`
  });
  _releaseEsimDownloadBtn();
}

async function resumeEsimDownload() {
  const btn = document.getElementById('btn-esim-download');
  if (!btn || isManagedPollActive('euicc_download') || esimDownloadTask?.submitting) return;
  if (esimDownloadTask || btn.dataset.keepBusy === '1') {
    // 会话过期或刷新后，按原编号继续查询，不再提交激活码。
    startEsimDownloadPolling(true);
    return;
  }
  const seq = esimDownloadSeq;
  const res = await apiCall('euicc.download_status');
  if (seq !== esimDownloadSeq || !res?.ok || !res.download || isManagedPollActive('euicc_download')) return;
  if (!acceptEsimOverviewDownload(res.download)) return;
  renderEsimDownloadBanner(res.download);
  if (res.download.running) startEsimDownloadPolling();
}

function startEsimDownloadPolling(immediate = false) {
  const task = esimDownloadTask;
  const query = task?.operation_id ? { operation_id: task.operation_id, slot: task.slot } : {};
  const btn = document.getElementById('btn-esim-download');
  if (btn) {
    btn.dataset.keepBusy = '1';
    btn.disabled = true;
    btn.innerText = '⏳ 正在向芯片分片写卡中，请勿拔卡...';
  }
  startManagedPoll('euicc_download', async () => {
    const res = await apiCall('euicc.download_status', query);
    if (task !== esimDownloadTask) return { stop: true };
    if (task && (res?.needs_confirmation || (res?.ok && !matchesEsimDownload(task, res.download)))) {
      markEsimDownloadUncertain(task);
      showToast('写卡任务无法匹配，结果待核实，请刷新号码和回执', false);
      return { stop: true };
    }
    if (!res?.ok || !res.download) return { error: true };
    const dl = res.download;
    if (dl.running) {
      renderEsimDownloadBanner(dl);
      return { stop: false };
    }
    const slot = normalizeEsimSlot(dl.slot) || getSelectedEsimSlot();
    if (dl.phase === 'checked') {
      trackEsimDownload(null);
      _releaseEsimDownloadBtn();
      renderEsimDownloadBanner(dl);
    } else if (dl.needs_confirmation || dl.ok == null) {
      markEsimDownloadUncertain(task, dl);
      showToast(dl.msg || dl.error || '写卡结果待核实，请先刷新号码和回执', false);
    } else {
      renderEsimDownloadBanner(dl);
      trackEsimDownload(null);
      _releaseEsimDownloadBtn();
      if (dl.ok) {
        showToast(dl.msg || 'eSIM 写入成功！', !dl.warning);
        if (task?.form && slot === getSelectedEsimSlot() && task.form === JSON.stringify(esimDownloadForm())) clearEsimForm();
      } else {
        showToast('写卡失败: ' + (dl.error || dl.msg || ''), false);
      }
    }
    // 离开卡片子页时只作废写卡前的概览和在途请求，返回时由 switchEsimSubtab 补读。
    if (normalizeEsimSlot(esimOverviewCache?.slot) === slot) esimOverviewCache = null;
    if (esimOverviewPendingSlot === slot) {
      ++esimOverviewReqSeq;
      finishEsimOverviewRead();
    }
    if (slot === getSelectedEsimSlot() && isEsimCardSubtab()) loadEsimOverview(true, true);
    if (typeof window.loadSimOverview === 'function') window.loadSimOverview(false);
    return { stop: true };
  }, 1500, {
    immediate,
    maxErrors: 15,
    errorToast: 'eSIM 写卡进度轮询连续失败，请刷新核实卡片写入结果',
    onMaxErrors: () => { if (task === esimDownloadTask) markEsimDownloadUncertain(task); }
  });
}

function esimInstallOnly() {
  return document.getElementById('esim-install-only')?.checked === true;
}

function esimHTTPSNodes(info) {
  return Array.isArray(info?.download_proxies)
    ? info.download_proxies.filter(p => /^vpn:[a-f0-9]+$/.test(p?.id) && typeof p.name === 'string')
    : [];
}

function renderEsimDownloadProxies() {
  const proxy = document.getElementById('esim-download-proxy');
  const group = document.getElementById('esim-https-nodes');
  if (!proxy || !group) return;
  const previous = proxy.value;
  const options = esimHTTPSNodes(esimOverviewCache).map(p => {
    const option = document.createElement('option');
    option.value = p.id;
    option.textContent = p.name;
    return option;
  });
  group.replaceChildren(...options);
  group.hidden = !options.length;
  // 更新节点时浏览器可能自动选回首项。原节点消失后必须由用户重新选择。
  proxy.value = previous;
  if (previous && !proxy.value) proxy.dataset.unavailable = '1';
  onEsimDownloadOptions();
}

function onEsimDownloadOptions() {
  const only = esimInstallOnly();
  const proxy = document.getElementById('esim-download-proxy');
  const system = document.getElementById('esim-system-network');
  if (proxy && system) {
    if (only && (!system.disabled || (!proxy.value && !proxy.dataset.unavailable))) {
      const uk = esimHTTPSNodes(esimOverviewCache).filter(p => p.uk === true);
      proxy.value = uk.length === 1 ? uk[0].id : '';
    }
    if (proxy.value) delete proxy.dataset.unavailable;
    system.disabled = only;
  }
  for (const id of ['esim-auto-enable', 'esim-attach-imei']) {
    const el = document.getElementById(id);
    if (!el) continue;
    if (only) el.checked = false;
    el.disabled = only;
  }
  document.getElementById('esim-install-hint')?.classList.toggle('hidden', !only);
  document.getElementById('esim-proxy-hint')?.classList.toggle('hidden', proxy?.value === 'default');
}

function esimDownloadForm() {
  const read = id => (document.getElementById(id)?.value || '').trim();
  const only = esimInstallOnly();
  const proxy = read('esim-download-proxy');
  return {
    activation_code: read('esim-lpa-input'),
    smdp: read('esim-smdp-input'),
    matching_id: read('esim-mid-input'),
    confirmation_code: read('esim-cc-input'),
    nickname: read('esim-nick-input'),
    ...(only ? { install_only: true } : {}),
    ...(proxy && proxy !== 'default' ? { download_proxy: proxy } : {}),
    auto_enable: !only && !!document.getElementById('esim-auto-enable')?.checked,
    auto_notify: !!document.getElementById('esim-auto-notify')?.checked,
    attach_imei: !only && !!document.getElementById('esim-attach-imei')?.checked
  };
}

async function submitEsimDownload() {
  if (isManagedPollActive('euicc_download') || esimDownloadTask?.submitting) return;
  if (esimDownloadTask) {
    if (esimDownloadTask.uncertain && confirm(`已核实 SIM ${esimDownloadTask.slot} 的号码与回执？确定将结束本次跟踪，取消将重新查询结果。两者都不会再次写卡。`)) {
      const task = esimDownloadTask;
      if (task.confirmable) {
        const ack = await apiCall('euicc.download_ack', { slot: task.slot, operation_id: task.operation_id });
        if (task !== esimDownloadTask) return;
        if (!ack?.ok) return showToast(ack?.error || '未能保存核对结果，请重新查询', false);
      }
      trackEsimDownload(null);
      _releaseEsimDownloadBtn();
      document.getElementById('esim-dl-banner')?.classList.add('hidden');
    } else {
      startEsimDownloadPolling(true);
    }
    return;
  }
  const slot = getSelectedEsimSlot();
  if (blockEsimWrite(slot)) return;
  const current = normalizeEsimSlot(esimOverviewCache?.slot) === slot ? esimOverviewCache : null;
  if (current?.profiles_ok === false) return showToast('号码列表不可用，请先刷新再写卡', false);
  const form = esimDownloadForm();
  if (form.install_only) {
    if (normalizeEsimSlot(document.getElementById('esim-slot-select')?.value) !== 2) {
      return showToast('仅安装模式只允许写入 SIM 2，请核对顶部卡槽', false);
    }
    if (esimOverviewPendingSlot || !current?.chip?.eid || !current.profiles_ok || current.partial ||
        normalizeEsimSlot(current.active_data_slot) !== 1) {
      return showToast('请先确认 SIM 1 上网并刷新 SIM 2 号码列表，本次未提交', false);
    }
  }
  const proxy = form.download_proxy;
  if (document.getElementById('esim-download-proxy')?.value === '' || (form.install_only && !proxy) ||
      (proxy && proxy !== 'vowifi' && !esimHTTPSNodes(current).some(p => p.id === proxy))) {
    return showToast('请重新选择可用的下载代理，本次未提交', false);
  }
  if (!form.activation_code && !form.smdp) {
    return showToast('请先上传/粘贴 eSIM 二维码图片，或输入 LPA 激活码 / SM-DP+ 地址', false);
  }
  return withBusy('btn-esim-download', async () => {
    const bytes = crypto.getRandomValues(new Uint8Array(16));
    const operation_id = Array.from(bytes, n => n.toString(16).padStart(2, '0')).join('');
    const task = { slot, operation_id, submitting: true, form: JSON.stringify(form) };
    trackEsimDownload(task);
    document.getElementById('esim-dl-banner')?.classList.add('hidden');
    showToast(`正在校验激活码并启动 SIM ${slot} 在线写卡任务...`);
    const res = await apiCall('euicc.download', {
      slot, operation_id, eid: current?.chip?.eid || '', ...form
    }, { timeout: 130000 }).catch(() => null);
    task.submitting = false;
    if (task !== esimDownloadTask) return;
    if (res?.accepted === false && !res.ok && !res.needs_confirmation) {
      trackEsimDownload(null);
      const pending = normalizeEsimSlot(res.pending_slot);
      showToast((pending ? `SIM ${pending} · ` : '') + (res.error || '启动写卡失败'), false);
      if (pending) await resumeEsimDownload();
    } else if (res?.ok && !res.needs_confirmation && matchesEsimDownload(task, res.download)) {
      renderEsimDownloadBanner(res.download);
      startEsimDownloadPolling();
    } else {
      // 只有服务端明确拒绝才允许重新提交。网络错误文案不能证明写卡尚未受理。
      showToast('提交状态未知，正在核对后台任务，请勿重复提交激活码', false);
      startEsimDownloadPolling(true);
    }
  }, '⏳ 启动写卡...', 'euicc.download');
}

const esimOpModalState = {
  open: false,
  opId: '',
  action: 'enable',
  slot: 2,
  title: '',
  maskedIccid: '',
  startedAt: 0,
  apiDone: false,
  finished: false,
  errored: false,
  pollTimer: null,
  elapsedTimer: null,
  wfcTimer: null,
  wfcStartedAt: 0,
  lastBackendLogsCount: 0,
  seenWfcEvents: new Set(),
  lastWfcState: '',
  userScrolledUp: false,
  entries: []
};

function generateEsimOpId() {
  try {
    if (typeof crypto !== 'undefined' && typeof crypto.getRandomValues === 'function') {
      const bytes = crypto.getRandomValues(new Uint8Array(8));
      return Array.from(bytes, n => n.toString(16).padStart(2, '0')).join('');
    }
  } catch (_) {}
  let out = '';
  for (let i = 0; i < 16; i++) {
    out += Math.floor(Math.random() * 16).toString(16);
  }
  return out;
}

function maskEsimIccidDisplay(iccid) {
  const s = String(iccid || '').trim();
  if (!s) return '';
  if (s.length >= 10) return `${s.slice(0, 4)}…${s.slice(-4)}`;
  return s.length >= 4 ? `…${s.slice(-4)}` : '';
}

function formatOpTimeNow() {
  try {
    return new Date().toLocaleTimeString('zh-CN', { hour12: false });
  } catch (_) {
    return '--:--:--';
  }
}

function renderEsimOpLogs() {
  const box = document.getElementById('esim-op-logs');
  if (!box) return;
  const toneCls = {
    info: 'text-slate-300',
    active: 'text-cyan-300',
    success: 'text-emerald-300 font-semibold',
    warn: 'text-amber-300',
    error: 'text-rose-300 font-semibold'
  };
  box.innerHTML = esimOpModalState.entries.map(item => (
    `<div class="${toneCls[item.tone] || toneCls.info}">${escapeHtml(item.text)}</div>`
  )).join('');
  if (!esimOpModalState.userScrolledUp) {
    box.scrollTop = box.scrollHeight;
  }
}

function appendEsimOpLog(text, tone = 'info', rawStamped = false) {
  const line = String(text || '').trim();
  if (!line) return;
  const bodyOf = s => {
    const idx = s.indexOf('] ');
    return idx >= 0 ? s.slice(idx + 2) : s;
  };
  const body = bodyOf(line);
  const last = esimOpModalState.entries[esimOpModalState.entries.length - 1];
  if (last && bodyOf(last.text) === body) return;
  const finalLine = rawStamped || line.startsWith('[') ? line : `[${formatOpTimeNow()}] ${line}`;
  esimOpModalState.entries.push({ text: finalLine, tone });
  if (esimOpModalState.entries.length > 100) {
    esimOpModalState.entries.splice(0, esimOpModalState.entries.length - 100);
  }
  renderEsimOpLogs();
}

function _setEsimOpPill(elId, state, labelText = null) {
  const el = document.getElementById(elId);
  if (!el) return;
  if (labelText) el.textContent = labelText;
  const base = 'px-2.5 py-1.5 rounded-xl border text-center truncate transition ';
  if (state === 'active') {
    el.className = base + 'border-cyan-500/45 bg-cyan-500/15 text-cyan-200 animate-pulse';
  } else if (state === 'done') {
    el.className = base + 'border-emerald-500/40 bg-emerald-500/15 text-emerald-300 font-semibold';
  } else if (state === 'warn') {
    el.className = base + 'border-amber-500/40 bg-amber-500/15 text-amber-300';
  } else if (state === 'error') {
    el.className = base + 'border-rose-500/45 bg-rose-500/15 text-rose-300 font-semibold';
  } else {
    el.className = base + 'border-slate-800 bg-slate-900/70 text-slate-400';
  }
}

function updateEsimOpSteps(phase, action, extra = {}) {
  const wfcBaseLabel = action === 'enable' ? '4. Wi-Fi Calling' : '4. 服务恢复';
  if (extra.errored) {
    if (extra.stage === 'wfc') {
      _setEsimOpPill('esim-op-step-chip', 'done');
      _setEsimOpPill('esim-op-step-reset', 'done');
      _setEsimOpPill('esim-op-step-cache', 'done');
      _setEsimOpPill('esim-op-step-wfc', 'error', wfcBaseLabel);
    } else if (extra.stage === 'cache') {
      _setEsimOpPill('esim-op-step-chip', 'done');
      _setEsimOpPill('esim-op-step-reset', 'done');
      _setEsimOpPill('esim-op-step-cache', 'error');
      _setEsimOpPill('esim-op-step-wfc', 'pending', wfcBaseLabel);
    } else if (extra.stage === 'reset') {
      _setEsimOpPill('esim-op-step-chip', 'done');
      _setEsimOpPill('esim-op-step-reset', 'error');
      _setEsimOpPill('esim-op-step-cache', 'pending');
      _setEsimOpPill('esim-op-step-wfc', 'pending', wfcBaseLabel);
    } else {
      _setEsimOpPill('esim-op-step-chip', 'error');
      _setEsimOpPill('esim-op-step-reset', 'pending');
      _setEsimOpPill('esim-op-step-cache', 'pending');
      _setEsimOpPill('esim-op-step-wfc', 'pending', wfcBaseLabel);
    }
    return;
  }
  switch (phase) {
    case 'start':
    case 'vowifi_stop':
    case 'euicc_open':
    case 'apdu':
    case 'euicc_written':
      _setEsimOpPill('esim-op-step-chip', 'active');
      _setEsimOpPill('esim-op-step-reset', 'pending');
      _setEsimOpPill('esim-op-step-cache', 'pending');
      _setEsimOpPill('esim-op-step-wfc', 'pending', wfcBaseLabel);
      break;
    case 'modem_reset':
    case 'sim_probe':
      _setEsimOpPill('esim-op-step-chip', 'done');
      _setEsimOpPill('esim-op-step-reset', 'active');
      _setEsimOpPill('esim-op-step-cache', 'pending');
      _setEsimOpPill('esim-op-step-wfc', 'pending', wfcBaseLabel);
      break;
    case 'euicc_refresh':
      _setEsimOpPill('esim-op-step-chip', 'done');
      _setEsimOpPill('esim-op-step-reset', 'done');
      _setEsimOpPill('esim-op-step-cache', 'active');
      _setEsimOpPill('esim-op-step-wfc', 'pending', wfcBaseLabel);
      break;
    case 'vowifi_check':
    case 'vowifi_start':
    case 'vowifi_started':
    case 'wfc_connecting':
      _setEsimOpPill('esim-op-step-chip', 'done');
      _setEsimOpPill('esim-op-step-reset', 'done');
      _setEsimOpPill('esim-op-step-cache', 'done');
      _setEsimOpPill('esim-op-step-wfc', 'active', wfcBaseLabel);
      break;
    case 'vowifi_skip':
      _setEsimOpPill('esim-op-step-chip', 'done');
      _setEsimOpPill('esim-op-step-reset', 'done');
      _setEsimOpPill('esim-op-step-cache', 'done');
      _setEsimOpPill('esim-op-step-wfc', 'warn', '4. 跳过自启');
      break;
    case 'wfc_done':
    case 'done':
      _setEsimOpPill('esim-op-step-chip', 'done');
      _setEsimOpPill('esim-op-step-reset', 'done');
      _setEsimOpPill('esim-op-step-cache', 'done');
      _setEsimOpPill('esim-op-step-wfc', extra.wfcState || 'done', extra.wfcLabel || wfcBaseLabel);
      break;
    default:
      break;
  }
}

function updateEsimOpElapsed() {
  const el = document.getElementById('esim-op-elapsed');
  if (!el || !esimOpModalState.startedAt) return;
  const sec = Math.max(0, Math.floor((Date.now() - esimOpModalState.startedAt) / 1000));
  el.textContent = `已用时 ${sec}s`;
}

function stopEsimOpModalTimers() {
  if (esimOpModalState.pollTimer) {
    clearTimeout(esimOpModalState.pollTimer);
    esimOpModalState.pollTimer = null;
  }
  if (esimOpModalState.elapsedTimer) {
    if (typeof clearInterval === 'function') clearInterval(esimOpModalState.elapsedTimer);
    esimOpModalState.elapsedTimer = null;
  }
  if (esimOpModalState.wfcTimer) {
    clearTimeout(esimOpModalState.wfcTimer);
    esimOpModalState.wfcTimer = null;
  }
}

function openEsimOpModal({ opId, action, slot, title, iccid }) {
  const modal = document.getElementById('esim-op-modal');
  if (!modal) return false;
  stopEsimOpModalTimers();
  const masked = maskEsimIccidDisplay(iccid);
  const labelName = title || (masked ? `号码 ${masked}` : 'eSIM 号码');
  const verbText = action === 'enable' ? '正在启用' : '正在停用';

  Object.assign(esimOpModalState, {
    open: true,
    opId,
    action,
    slot,
    title: labelName,
    maskedIccid: masked,
    startedAt: Date.now(),
    apiDone: false,
    finished: false,
    errored: false,
    wfcStartedAt: 0,
    lastBackendLogsCount: 0,
    seenWfcEvents: new Set(),
    lastWfcState: '',
    userScrolledUp: false,
    entries: []
  });

  const dot = document.getElementById('esim-op-dot');
  if (dot) dot.className = 'w-2.5 h-2.5 rounded-full bg-cyan-400 animate-pulse shrink-0';
  const titleEl = document.getElementById('esim-op-title');
  if (titleEl) titleEl.textContent = `${verbText}「${labelName}」`;
  const subEl = document.getElementById('esim-op-subtitle');
  if (subEl) subEl.textContent = [`SIM ${slot}`, masked ? `ICCID ${masked}` : '', action === 'enable' ? '切卡后将自动检查并拉起策略关联服务' : '停用前将检查并释放正在占用副卡的通信服务'].filter(Boolean).join(' · ');
  const phaseEl = document.getElementById('esim-op-phase');
  if (phaseEl) phaseEl.textContent = '正在向设备提交请求...';
  const apduEl = document.getElementById('esim-op-apdu');
  if (apduEl) {
    apduEl.textContent = 'APDU 0';
    apduEl.classList.add('hidden');
  }
  const hintEl = document.getElementById('esim-op-hint');
  if (hintEl) hintEl.textContent = '关闭弹窗不会中断后台执行，完成后页面会自动刷新';
  const closeBtn = document.getElementById('btn-esim-op-close');
  if (closeBtn) {
    closeBtn.textContent = '后台继续并关闭';
    closeBtn.className = 'px-4 py-1.5 rounded-xl bg-slate-800 hover:bg-slate-700 text-slate-200 border border-slate-700 font-medium transition shrink-0 self-end sm:self-auto';
  }
  const logsEl = document.getElementById('esim-op-logs');
  if (logsEl && !logsEl._esimOpScrollBound && typeof logsEl.addEventListener === 'function') {
    logsEl._esimOpScrollBound = true;
    logsEl.addEventListener('scroll', () => {
      const nearBottom = logsEl.scrollHeight - logsEl.scrollTop - logsEl.clientHeight <= 24;
      esimOpModalState.userScrolledUp = !nearBottom;
    });
  }

  updateEsimOpSteps('start', action);
  updateEsimOpElapsed();
  appendEsimOpLog(`${verbText} SIM ${slot}「${labelName}」，正在向设备发送指令...`, 'active');
  modal.classList.remove('hidden');
  if (typeof setInterval === 'function') {
    esimOpModalState.elapsedTimer = setInterval(updateEsimOpElapsed, 1000);
  }
  return true;
}

function closeEsimOpModal() {
  const modal = document.getElementById('esim-op-modal');
  esimOpModalState.open = false;
  stopEsimOpModalTimers();
  if (modal) modal.classList.add('hidden');
}

function applyEsimOpBackendSnapshot(op) {
  if (!op || !esimOpModalState.open) return;
  const apdu = Number(op.apdu_count || 0);
  const apduEl = document.getElementById('esim-op-apdu');
  if (apduEl && apdu > 0) {
    apduEl.textContent = `APDU ${apdu}`;
    apduEl.classList.remove('hidden');
  }
  const phaseEl = document.getElementById('esim-op-phase');
  if (phaseEl && op.msg) {
    phaseEl.textContent = op.msg;
  }
  if (Array.isArray(op.logs)) {
    for (let i = esimOpModalState.lastBackendLogsCount; i < op.logs.length; i++) {
      const line = String(op.logs[i] || '');
      const tone = /失败|错误|异常|error/i.test(line) ? 'error'
        : /跳过|未开启|暂缓/.test(line) ? 'warn'
        : /成功|完成|已启用|已停用|已启动/.test(line) ? 'success'
        : 'info';
      appendEsimOpLog(line, tone, true);
    }
    esimOpModalState.lastBackendLogsCount = Math.max(esimOpModalState.lastBackendLogsCount, op.logs.length);
  }
  if (op.phase && op.phase !== 'done' && op.phase !== 'error') {
    updateEsimOpSteps(op.phase, esimOpModalState.action);
  }
}

async function syncEsimOpBackendOnce(opId, slot) {
  const res = await apiCall('euicc.op_status', { slot, op_id: opId }, { timeout: 6000, skipAuthHandling: true }).catch(() => null);
  if (!esimOpModalState.open || esimOpModalState.opId !== opId) return null;
  if (res?.matched && res.op) {
    applyEsimOpBackendSnapshot(res.op);
  }
  return res;
}

function scheduleEsimOpProgressPoll(opId, slot) {
  if (!esimOpModalState.open || esimOpModalState.opId !== opId || esimOpModalState.apiDone) return;
  esimOpModalState.pollTimer = setTimeout(async () => {
    esimOpModalState.pollTimer = null;
    await syncEsimOpBackendOnce(opId, slot);
    if (esimOpModalState.open && esimOpModalState.opId === opId && !esimOpModalState.apiDone) {
      scheduleEsimOpProgressPoll(opId, slot);
    }
  }, 700);
}

function finalizeEsimOpModal(ok, summaryText, opts = {}) {
  if (!esimOpModalState.open) return;
  esimOpModalState.finished = true;
  esimOpModalState.errored = !ok;
  stopEsimOpModalTimers();
  updateEsimOpElapsed();

  const dot = document.getElementById('esim-op-dot');
  if (dot) {
    dot.className = ok
      ? 'w-2.5 h-2.5 rounded-full bg-emerald-400 shrink-0'
      : (opts.warn ? 'w-2.5 h-2.5 rounded-full bg-amber-400 shrink-0' : 'w-2.5 h-2.5 rounded-full bg-rose-400 shrink-0');
  }
  const phaseEl = document.getElementById('esim-op-phase');
  if (phaseEl && summaryText) phaseEl.textContent = summaryText;
  const hintEl = document.getElementById('esim-op-hint');
  if (hintEl) hintEl.textContent = ok ? '所有状态已自动同步到当前页面' : '请核对下方日志提示后再重试';
  const closeBtn = document.getElementById('btn-esim-op-close');
  if (closeBtn) {
    closeBtn.textContent = ok ? '完成并关闭' : '关闭';
    closeBtn.className = ok
      ? 'px-4 py-1.5 rounded-xl bg-emerald-500 hover:bg-emerald-400 text-slate-950 font-bold transition shrink-0 self-end sm:self-auto'
      : 'px-4 py-1.5 rounded-xl bg-rose-500/20 hover:bg-rose-500/30 text-rose-200 border border-rose-500/40 font-semibold transition shrink-0 self-end sm:self-auto';
  }
  if (ok) {
    updateEsimOpSteps('done', esimOpModalState.action, {
      wfcState: opts.wfcState || 'done',
      wfcLabel: opts.wfcLabel || (esimOpModalState.action === 'enable' ? '4. Wi-Fi Calling' : '4. 服务恢复')
    });
  } else {
    updateEsimOpSteps('error', esimOpModalState.action, { errored: true, stage: opts.errorStage || 'chip' });
  }
}

function startEsimOpVowifiFollow(opId, slot) {
  if (!esimOpModalState.open || esimOpModalState.opId !== opId) return;
  esimOpModalState.wfcStartedAt = Date.now();
  esimOpModalState.lastWfcState = '';
  updateEsimOpSteps('wfc_connecting', 'enable');
  const phaseEl = document.getElementById('esim-op-phase');
  if (phaseEl) phaseEl.textContent = '正在连接 Wi-Fi Calling（建立隧道与 IMS 注册）...';
  const hintEl = document.getElementById('esim-op-hint');
  if (hintEl) hintEl.textContent = '号码已切换，正在跟踪 Wi-Fi Calling 上线；可随时关闭此窗口';
  appendEsimOpLog('正在实时跟踪 Wi-Fi Calling 隧道与 IMS 注册状态...', 'active');

  const tick = async () => {
    if (!esimOpModalState.open || esimOpModalState.opId !== opId) return;
    const res = await apiCall('vowifi.status', {}, { timeout: 8000, skipAuthHandling: true }).catch(() => null);
    if (!esimOpModalState.open || esimOpModalState.opId !== opId) return;

    const st = res?.status || {};
    if (res?.ok && res.status) {
      try {
        renderVowifiStatus({ ...res, config: res.config || vowifiLastConfigObj }, false, true);
      } catch (_) {}

      const stState = String(st.state || '');
      const stateLabel = String(st.state_label || stState || '');
      if (stState && stState !== esimOpModalState.lastWfcState) {
        esimOpModalState.lastWfcState = stState;
        if (phaseEl && stateLabel) phaseEl.textContent = `Wi-Fi Calling：${stateLabel}`;
        if (stateLabel && stState !== 'registered') {
          appendEsimOpLog(`Wi-Fi Calling 状态：${stateLabel}`, stState === 'backoff_wait' ? 'warn' : 'info');
        }
      }

      if (Array.isArray(st.events)) {
        for (const ev of st.events) {
          const msg = typeof ev === 'string'
            ? ev
            : [ev?.time || ev?.ts, ev?.msg || ev?.message || ev?.event].filter(Boolean).join(' ');
          const clean = String(msg || '').trim();
          if (clean && !esimOpModalState.seenWfcEvents.has(clean)) {
            esimOpModalState.seenWfcEvents.add(clean);
            appendEsimOpLog(clean, /error|fail|失败|拒绝|异常/i.test(clean) ? 'warn' : 'info');
          }
        }
      }

      if (isImsRegistered(st)) {
        const extra = st.msisdn ? `（${maskEsimIccidDisplay(st.msisdn) || '已注册'}）` : '';
        appendEsimOpLog(`✅ Wi-Fi Calling 已注册上线${extra}`, 'success');
        finalizeEsimOpModal(true, '号码已启用，Wi-Fi Calling 已在线', { wfcState: 'done', wfcLabel: '4. 已上线' });
        loadVowifiStatus(false, true);
        return;
      }

      const elapsedWfcMs = Date.now() - esimOpModalState.wfcStartedAt;
      if (stState === 'profile_blocked' || stState === 'error' || (stState === 'stopped' && elapsedWfcMs > 4000)) {
        const errDetail = st.last_error || stState;
        appendEsimOpLog(`⚠️ Wi-Fi Calling 未完成上线：${errDetail}`, 'error');
        finalizeEsimOpModal(false, 'Wi-Fi Calling 启动受阻或异常，请进入「VoWiFi 配置」查看详情', { errorStage: 'wfc' });
        loadVowifiStatus(false, true);
        return;
      }
    }

    if (Date.now() - esimOpModalState.wfcStartedAt >= 90000) {
      appendEsimOpLog('⌛ Wi-Fi Calling 仍在后台连接（已超过 90s 观察窗口），可点击「Wi-Fi Calling」徽章查看详情', 'warn');
      finalizeEsimOpModal(true, '号码已启用，Wi-Fi Calling 正在后台继续注册', { warn: true, wfcState: 'warn', wfcLabel: '4. 后台连接中' });
      loadVowifiStatus(false, true);
      return;
    }

    esimOpModalState.wfcTimer = setTimeout(tick, 1500);
  };

  tick();
}

async function toggleEsimProfile(iccid, isdp_aid, action, slot, eid = '') {
  if (blockEsimWrite(slot)) return;
  const targetSlot = normalizeEsimSlot(slot);
  if (!targetSlot) return;
  if (targetSlot === 2 && sim2Standby.protected &&
      !confirm('切换或停用号码可能中断当前 Wi-Fi 通话服务。已预约双待，切号后不会自动启动服务，确认继续？')) return;
  const reqSeq = esimOverviewReqSeq;
  const matchedProf = Array.isArray(esimOverviewCache?.profiles)
    ? esimOverviewCache.profiles.find(p => p && p.iccid === iccid)
    : null;
  const profTitle = matchedProf?.nickname || matchedProf?.provider || '';
  const opId = generateEsimOpId();

  return withBusy(null, async () => {
    clearEsimSwrTimer();
    const lockedSiblings = Array.from(document.querySelectorAll?.('#esim-profiles-list [data-action="toggleEsimProfile"]') || [])
      .filter(b => b && !b.disabled);
    lockedSiblings.forEach(b => { b.disabled = true; });
    const cacheMeta = document.getElementById('esim-cache-meta');
    const prevCacheText = cacheMeta ? (cacheMeta.innerText || cacheMeta.textContent || '') : '';
    const prevCacheHidden = cacheMeta ? cacheMeta.classList.contains('hidden') : true;
    const busyCacheText = action === 'enable' ? '正在启用号码并刷新卡槽，请稍候…' : '正在停用号码并刷新卡槽，请稍候…';
    if (cacheMeta) {
      cacheMeta.innerText = busyCacheText;
      cacheMeta.classList.remove('hidden');
    }
    const modalOpened = openEsimOpModal({ opId, action, slot: targetSlot, title: profTitle, iccid });
    if (modalOpened) {
      scheduleEsimOpProgressPoll(opId, targetSlot);
    }
    try {
      showToast(action === 'enable' ? '正在启用该 eSIM 号码...' : '正在停用该 eSIM 号码...');
      const res = await apiCall(action === 'enable' ? 'euicc.enable' : 'euicc.disable', {
        slot: targetSlot,
        eid,
        iccid,
        isdp_aid,
        op_id: opId,
        auto_notify: false
      }, { timeout: 90000 });
      esimOpModalState.apiDone = true;
      if (esimOpModalState.pollTimer) {
        clearTimeout(esimOpModalState.pollTimer);
        esimOpModalState.pollTimer = null;
      }
      if (modalOpened && esimOpModalState.open && esimOpModalState.opId === opId) {
        await syncEsimOpBackendOnce(opId, targetSlot);
      }

      if (res && res.ok) {
        const baseMsg = [res.msg || '号码状态切换成功', res.vowifi_restore_skipped].filter(Boolean).join(' · ');
        const toastMsg = res.vowifi_auto_started
          ? `${baseMsg}（已按卡策略自动拉起 VoWiFi）`
          : res.vowifi_auto_start_error
          ? `${baseMsg}（VoWiFi 自动启动未完成：${res.vowifi_auto_start_error}）`
          : (action === 'enable' && res.vowifi_auto_start_disabled)
          ? `${baseMsg}（该卡未开启切卡自启 VoWiFi，可在「VoWiFi 配置」中勾选）`
          : baseMsg;
        showToast(toastMsg, !res.warning && !res.refresh_error && !res.vowifi_auto_start_error);
        if (res.vowifi_auto_started || res.vowifi_quiesced || res.vowifi_restored || targetSlot === 2) {
          loadVowifiStatus(false, true);
        }
        await refreshEsimAfterWrite(targetSlot, res.overview, reqSeq);
        if (typeof window.loadSimOverview === 'function') window.loadSimOverview(false);

        if (modalOpened && esimOpModalState.open && esimOpModalState.opId === opId) {
          if (action === 'enable' && res.vowifi_auto_started) {
            startEsimOpVowifiFollow(opId, targetSlot);
          } else if (res.vowifi_auto_start_error) {
            appendEsimOpLog(`⚠️ VoWiFi 自动启动未完成：${res.vowifi_auto_start_error}`, 'warn');
            finalizeEsimOpModal(true, `${baseMsg}（VoWiFi 启动未完成）`, { warn: true, wfcState: 'warn', wfcLabel: '4. 启动失败' });
          } else if (action === 'enable' && res.vowifi_auto_start_disabled) {
            appendEsimOpLog('该号码未开启切卡自启 Wi-Fi Calling，可在「VoWiFi 配置」中勾选。', 'warn');
            finalizeEsimOpModal(true, baseMsg, { wfcState: 'warn', wfcLabel: '4. 跳过自启' });
          } else if (res.vowifi_restore_skipped) {
            appendEsimOpLog(res.vowifi_restore_skipped, 'warn');
            finalizeEsimOpModal(true, baseMsg, { wfcState: 'warn', wfcLabel: '4. 暂缓恢复' });
          } else if (res.vowifi_restored) {
            appendEsimOpLog('✅ 原有 Wi-Fi Calling 会话已恢复启动', 'success');
            finalizeEsimOpModal(true, baseMsg, { wfcState: 'done', wfcLabel: '4. 已恢复' });
          } else {
            appendEsimOpLog(`✅ ${baseMsg}`, 'success');
            finalizeEsimOpModal(true, baseMsg, {
              wfcState: 'done',
              wfcLabel: action === 'enable' ? '4. 已完成' : (res.vowifi_quiesced ? '4. 已释放' : '4. 无需处理')
            });
          }
        }
      } else {
        const errMsg = res?.error || '操作结果待核实，请刷新号码列表，勿重复操作';
        showToast(errMsg, false);
        if (modalOpened && esimOpModalState.open && esimOpModalState.opId === opId) {
          appendEsimOpLog(`❌ ${errMsg}`, 'error');
          finalizeEsimOpModal(false, errMsg, { errorStage: 'chip' });
        }
        if (normalizeEsimSlot(esimOverviewCache?.slot) === targetSlot) esimOverviewCache = null;
        if (targetSlot === getSelectedEsimSlot() && isEsimCardSubtab()) await loadEsimOverview(true);
        if (targetSlot === 2 || res?.vowifi_quiesced || res?.vowifi_restored) loadVowifiStatus(false, true);
      }
    } finally {
      lockedSiblings.forEach(b => { if (b.isConnected !== false) b.disabled = false; });
      if (cacheMeta && cacheMeta.innerText === busyCacheText) {
        cacheMeta.innerText = prevCacheText;
        cacheMeta.classList.toggle('hidden', prevCacheHidden);
      }
    }
  }, action === 'enable' ? '启用中...' : '停用中...', 'euicc.toggle');
}

async function promptEsimNickname(iccid, curNick, slot) {
  if (blockEsimWrite(slot)) return;
  if (!normalizeEsimSlot(slot)) return;
  const reqSeq = esimOverviewReqSeq;
  const next = prompt('请输入该 eSIM 号码的备注名称（支持中文与国旗 Emoji，留空则清除备注）：', curNick || '');
  if (next === null) return;
  showToast('正在保存号码备注...');
  const res = await apiCall('euicc.nickname', { slot, iccid, nickname: next.trim() });
  if (res && res.ok) {
    showToast(res.msg || '备注已保存');
    await refreshEsimAfterWrite(slot, res.overview, reqSeq);
    if (typeof window.loadSimOverview === 'function') window.loadSimOverview(false);
  } else {
    showToast('保存备注失败: ' + ((res && res.error) || ''), false);
  }
}

async function promptEsimPhone(iccid, curPhone, title, slot) {
  if (!normalizeEsimSlot(slot)) return;
  const reqSeq = esimOverviewReqSeq;
  const next = prompt(
    `为「${title || 'eSIM'}」录入/修改本机号码（留空则清除手动号码，恢复自动同步 VoWiFi 号码）：`,
    curPhone || '',
  );
  if (next === null) return;
  showToast('正在保存本机号码...');
  const res = await apiCall('euicc.set_phone', { slot, iccid, phone: next.trim() });
  if (res && res.ok) {
    showToast(res.msg || '号码已保存');
    await refreshEsimAfterWrite(slot, res.overview, reqSeq);
    if (typeof window.loadSimOverview === 'function') window.loadSimOverview(false);
    loadVowifiMessages(false);
    if (typeof loadVowifiStatus === 'function') loadVowifiStatus(false);
  } else {
    showToast('保存号码失败: ' + ((res && res.error) || ''), false);
  }
}

async function confirmDeleteEsimProfile(iccid, isdp_aid, title, isEnabled, slot, eid = '') {
  if (blockEsimWrite(slot)) return;
  const targetSlot = normalizeEsimSlot(slot);
  if (!targetSlot) return;
  const reqSeq = esimOverviewReqSeq;
  const warn = `⚠️ 危险操作确认：\n\n确定要从白卡芯片永久删除【${title}】(${iccid}) 吗？\n` +
    (isEnabled ? '（该号码当前处于启用态，系统将先自动停用再删除）\n' : '') +
    '注意：部分一次性海外二维码删除后需在运营商后台重新申请补发！';
  if (!confirm(warn)) return;
  return withBusy(null, async () => {
    clearEsimSwrTimer();
    showToast('正在从芯片安全删除号码并向运营商同步释放回执...');
    const res = await apiCall('euicc.delete', { slot: targetSlot, eid, iccid, isdp_aid, auto_notify: true }, { timeout: 90000 });
    if (res && res.ok) {
      showToast(res.msg || '已永久删除该 eSIM 号码', !res.warning && !res.refresh_error);
      if (res.vowifi_auto_started || res.vowifi_quiesced || res.vowifi_restored || targetSlot === 2) {
        loadVowifiStatus(false, true);
      }
      await refreshEsimAfterWrite(targetSlot, res.overview, reqSeq);
      if (typeof window.loadSimOverview === 'function') window.loadSimOverview(false);
    } else {
      showToast(res?.error || '删除结果待核实，请刷新号码列表，勿重复操作', false);
      if (normalizeEsimSlot(esimOverviewCache?.slot) === targetSlot) esimOverviewCache = null;
      if (targetSlot === getSelectedEsimSlot() && isEsimCardSubtab()) await loadEsimOverview(true);
      if (targetSlot === 2 || res?.vowifi_quiesced || res?.vowifi_restored) loadVowifiStatus(false, true);
    }
  }, '删除中...', 'euicc.delete');
}

async function processEsimNotifications(seq = 'all', slot = normalizeEsimSlot(esimOverviewCache?.slot), eid = esimOverviewCache?.chip?.eid || '') {
  if (blockEsimWrite(slot)) return;
  const targetSlot = normalizeEsimSlot(slot);
  if (!targetSlot) return;
  if (esimOverviewCache?.notifications_ok === false) return showToast('请先刷新回执列表', false);
  clearEsimSwrTimer();
  showToast('正在向运营商服务器同步并清理通知回执...');
  const res = await apiCall('euicc.notif_process', { slot: targetSlot, eid, seq, remove_after: true }, { timeout: 90000 });
  if (res && res.ok) {
    showToast(res.msg || '通知回执已处理完成');
    if (normalizeEsimSlot(esimOverviewCache?.slot) === targetSlot) esimOverviewCache = null;
    if (targetSlot === getSelectedEsimSlot() && isEsimCardSubtab()) await loadEsimOverview(true);
  } else {
    showToast('上报失败: ' + ((res && res.error) || ''), false);
    if (normalizeEsimSlot(esimOverviewCache?.slot) === targetSlot) esimOverviewCache = null;
    if (targetSlot === getSelectedEsimSlot() && isEsimCardSubtab()) await loadEsimOverview(true);
  }
}

async function removeEsimNotifications(seq = 'all', slot = normalizeEsimSlot(esimOverviewCache?.slot), eid = esimOverviewCache?.chip?.eid || '') {
  if (blockEsimWrite(slot)) return;
  const targetSlot = normalizeEsimSlot(slot);
  if (!targetSlot) return;
  if (esimOverviewCache?.notifications_ok === false) return showToast('请先刷新回执列表', false);
  if (seq === 'all' && !confirm('确定直接清空芯片内所有未上报的通知记录吗？（仅移除本地记录，不会通知运营商）')) return;
  clearEsimSwrTimer();
  const res = await apiCall('euicc.notif_remove', { slot: targetSlot, eid, seq }, { timeout: 90000 });
  if (res && res.ok) {
    showToast(res.msg || '通知记录已清空');
    if (normalizeEsimSlot(esimOverviewCache?.slot) === targetSlot) esimOverviewCache = null;
    if (targetSlot === getSelectedEsimSlot() && isEsimCardSubtab()) await loadEsimOverview(true);
  } else {
    showToast('移除失败: ' + ((res && res.error) || ''), false);
    if (normalizeEsimSlot(esimOverviewCache?.slot) === targetSlot) esimOverviewCache = null;
    if (targetSlot === getSelectedEsimSlot() && isEsimCardSubtab()) await loadEsimOverview(true);
  }
}

let vowifiPresetsCache = [];
let vowifiConfigLoaded = false;
let vowifiCurrentSubtab = 'euicc';
let vowifiPoliciesCache = {};
let vowifiOverviewLiveSig = '';
let vowifiKeepaliveMap = {};
let vowifiInboxView = 'threads';
let vowifiMobileInboxStage = 'list';
let vowifiActiveThreadId = '';
let vowifiInboxData = null;
let vowifiSearchTimer = null;
let vowifiLastStatusObj = {};
let vowifiLastConfigObj = {};
let vowifiStatusRequest = null;
let vowifiStandbyRevision = 0;
let vowifiSelectedCardTarget = '';
let vowifiCardFormDirty = false;
let vowifiCardEditGen = 0;
let vowifiCardDirtyBound = false;
let vowifiGlobalEditGen = 0;
let vowifiGlobalDirtyBound = false;
let vowifiPolicyWriteSeq = 0;
let vowifiStatusWriteSeq = 0;
let vowifiOpenCardSeq = 0;
let vowifiActiveWrites = 0;
let vowifiWriteQueue = Promise.resolve();

function enqueueVowifiWrite(task) {
  vowifiPolicyWriteSeq++;
  const run = vowifiWriteQueue.then(async () => {
    vowifiActiveWrites++;
    vowifiPolicyWriteSeq++;
    try {
      return await task();
    } finally {
      vowifiActiveWrites = Math.max(0, vowifiActiveWrites - 1);
      vowifiPolicyWriteSeq++;
    }
  });
  vowifiWriteQueue = run.catch(() => {});
  return run;
}
let esimForwardConfigGate = null;
window.vowifiLastConfigObj = vowifiLastConfigObj;

const ESIM_SUBTABS = ['euicc', 'inbox', 'vowifi', 'forward', 'install'];

function isEsimCardSubtab() {
  return vowifiCurrentSubtab === 'euicc' || vowifiCurrentSubtab === 'install';
}

function isEsimWorkspaceVisible() {
  const panel = document.getElementById('panel-esim');
  return Boolean(panel && !panel.classList.contains('hidden'));
}

window.isEsimWorkspaceVisible = isEsimWorkspaceVisible;
window.refreshEsimCardRouteView = function () {
  if (esimOverviewCache && isEsimCardSubtab()) {
    renderEsimOverview(esimOverviewCache);
  }
};

function gateEsimForwardConfig() {
  // 页面壳加载完两个模块后依次调用总览和转发配置。在 eSIM 入口限制后者的请求范围。
  const loadConfig = window.loadCommPushConfig;
  if (typeof loadConfig !== 'function' || loadConfig._isLazyStub || loadConfig === esimForwardConfigGate) return;
  esimForwardConfigGate = () => {
    if (!isEsimWorkspaceVisible() || vowifiCurrentSubtab === 'forward') return loadConfig();
  };
  window.registerActions({ loadCommPushConfig: esimForwardConfigGate });
}

function getActiveEsimSubtab() {
  return vowifiCurrentSubtab || 'euicc';
}

function switchEsimSubtab(sub, opts = {}) {
  const options = (opts && typeof opts === 'object' && !opts.nodeType) ? opts : {};
  vowifiCurrentSubtab = ESIM_SUBTABS.includes(sub) ? sub : 'euicc';
  ESIM_SUBTABS.forEach(key => {
    const panel = document.getElementById(`esim-subpanel-${key}`);
    const btn = document.getElementById(`esim-subtab-btn-${key}`);
    if (panel) panel.classList.toggle('hidden', key !== vowifiCurrentSubtab);
    if (btn) {
      btn.classList.toggle('subtab-active', key === vowifiCurrentSubtab);
      btn.setAttribute?.('aria-pressed', String(key === vowifiCurrentSubtab));
    }
  });

  if (!options.skipHashSync && isEsimWorkspaceVisible()) {
    window.syncUrlHash?.('esim', vowifiCurrentSubtab === 'euicc' ? '' : vowifiCurrentSubtab, !!options.replaceHash);
  }

  renderEsimStandbyProtection();
  const cardPage = isEsimCardSubtab();
  if (vowifiCurrentSubtab === 'install') {
    initEsimQrDropzoneEvents();
    onEsimDownloadOptions();
  }
  for (const id of ['eu-card-account', 'esim-slot-select', 'eu-chip-label']) {
    document.getElementById(id)?.classList.toggle('hidden', !cardPage);
  }
  document.getElementById('eu-ims-account')?.classList.toggle('hidden', cardPage);
  let inboxRequest;
  if (vowifiCurrentSubtab === 'vowifi') {
    loadVowifiStatus(!vowifiConfigLoaded);
  } else if (vowifiCurrentSubtab === 'inbox') {
    inboxRequest = loadVowifiMessages(false);
    loadVowifiStatus(false, true);
  } else if (vowifiCurrentSubtab === 'forward') {
    invokeAction('loadCommPushConfig');
    if (!vowifiConfigLoaded) loadVowifiStatus(true, false);
  } else if (esimOverviewPendingSlot !== getSelectedEsimSlot() &&
      normalizeEsimSlot(esimOverviewCache?.slot) !== getSelectedEsimSlot()) {
    loadEsimOverview(false);
  }
  syncVowifiPolling(String(vowifiLastStatusObj.state || 'stopped'));
  return inboxRequest;
}

function refreshEsimWorkspace() {
  loadEsimOverview(true);
  loadVowifiStatus(vowifiCurrentSubtab === 'vowifi', vowifiCurrentSubtab !== 'vowifi');
  if (vowifiCurrentSubtab === 'forward') invokeAction('loadCommPushConfig');
  if (vowifiCurrentSubtab === 'inbox') loadVowifiMessages(true);
}

function isImsRegistered(st) {
  return st.registered === true && (!st.state || st.state === 'registered');
}

// Form selections, the card's last observed profile and live IMS sessions
// are different things. Only a live line may originate a new message or call.
let vowifiCandidates = [];
let vowifiChosen = new Set();
let vowifiStopped = true;

function isVowifiLineID(id) {
  return typeof id === 'string' && /^[0-9a-f]{24}$/.test(id);
}

function vowifiLines() {
  const lines = vowifiLastStatusObj.lines;
  return Array.isArray(lines) && !vowifiStopped ? lines.filter(l => isVowifiLineID(l?.line_id)) : [];
}

function usingVowifiLines() {
  return vowifiLastConfigObj.multi_enabled === true || vowifiLines().length > 0;
}

function vowifiLineLabel(line) {
  const candidate = vowifiCandidates.find(c => c.line_id === line.line_id);
  const name = String(line.msisdn || candidate?.label || line.label || line.carrier || 'SIM 2')
    .replace(/[0-9a-f]{16,}/gi, '…');
  const tail = String(line.iccid_masked || candidate?.iccid_masked || '').slice(-4);
  return [name, tail && '…' + tail, '#' + line.line_id.slice(0, 6)].filter(Boolean).join(' · ');
}

function selectedVowifiLine(source, requireOnline = true) {
  if (!usingVowifiLines()) return {};
  const id = document.getElementById(`vowifi-${source}-line`)?.value;
  const line = vowifiLines().find(l => l.line_id === id);
  if (!line || (requireOnline && !isImsRegistered(line))) {
    showToast(source === 'sms' ? '请先选择已注册的发件号码' : '请在 Wi-Fi 通话中选择可用号码', false);
    return null;
  }
  return { line_id: line.line_id };
}

function onVowifiMultiChange(checked, input) {
  if (input) markVowifiGlobalDirty();
  const enabled = document.getElementById('vowifi-multi-enabled')?.checked;
  document.getElementById('vowifi-multi-options')?.classList.toggle('hidden', !enabled || sim2Standby.protected);
  if (input && isVowifiLineID(input.value)) {
    if (checked && vowifiChosen.size >= 8) {
      input.checked = false;
      return showToast('最多选择 8 个号码', false);
    }
    if (checked) vowifiChosen.add(input.value);
    else vowifiChosen.delete(input.value);
  }
  const count = document.getElementById('vowifi-multi-count');
  if (count) count.textContent = `已选 ${vowifiChosen.size} / 8 个号码`;
}

function renderVowifiProfiles(res, fill) {
  const cfg = res.config || {};
  vowifiCandidates = Array.isArray(res.multi_candidates)
    ? res.multi_candidates.filter(c => isVowifiLineID(c?.line_id)) : [];
  const toggle = document.getElementById('vowifi-multi-enabled');
  const list = document.getElementById('vowifi-multi-profiles');
  if (!toggle || !list) return;
  const saved = Array.isArray(cfg.multi_profiles) ? cfg.multi_profiles.filter(isVowifiLineID) : [];
  const summary = document.getElementById('vowifi-multi-summary');
  if (summary) summary.textContent = sim2Standby.protected
    ? (cfg.multi_enabled ? '请取消多号码待机并保存' : '双卡双待仅支持单号')
    : !Array.isArray(res.multi_candidates) ? '请先更新面板'
    : cfg.multi_enabled ? `已设置 ${saved.length} 个号码` : '已关闭';
  // Allow disabling an existing multi-line configuration explicitly. Never
  // erase a saved selection just because cellular standby became active.
  if (fill || sim2Standby.protected || vowifiConfigLoaded) {
    toggle.disabled = sim2Standby.protected ? !cfg.multi_enabled : !Array.isArray(res.multi_candidates);
  }
  if (fill) {
    toggle.checked = cfg.multi_enabled === true;
    vowifiChosen = new Set(saved);
    const busy = document.getElementById('vowifi-busy-call-mode');
    if (busy) busy.value = cfg.busy_call_mode === 'record' ? 'record' : 'reject';
  }
  // Don't drop a saved or edited selection when the eSIM cache expires.
  const profiles = new Map(vowifiCandidates.map(c => [c.line_id, c]));
  for (const id of vowifiChosen) if (!profiles.has(id)) profiles.set(id, { line_id: id });
  const profileList = [...profiles.values()];
  const html = profileList.map(c => {
    const selected = vowifiChosen.has(c.line_id);
    const hint = !c.available ? '待核对' : c.enabled ? '芯片当前' : '';
    const pol = Object.values(vowifiPoliciesCache || {}).find(v => v?.line_id === c.line_id) || null;
    const polHint = pol ? `<span class="text-[10px] font-mono text-purple-300">${escapeHtml(pol.preset || '')}/${escapeHtml(pol.route_mode || '')}</span>` : '';
    return `<div class="flex items-center justify-between gap-2 rounded-lg bg-slate-950 p-3">
      <label class="flex items-start gap-2 flex-1 min-w-0">
        <input type="checkbox" class="mt-0.5 shrink-0" data-change="onVowifiMultiChange" data-pass="checked" value="${c.line_id}" ${selected ? 'checked' : ''} ${!c.available && !selected ? 'disabled' : ''}>
        <span class="min-w-0 flex-1">
          <span class="block truncate">${escapeHtml(vowifiLineLabel(c))}</span>
          ${(hint || polHint) ? `<span class="flex flex-wrap items-center gap-1.5 mt-0.5 text-[10px]">${hint ? `<span class="text-cyan-300">${hint}</span>` : ''}${polHint}</span>` : ''}
        </span>
      </label>
      <button type="button" class="eu-action shrink-0" data-action="openCardVowifiConfig" ${dataArgs(c.line_id, c.iccid_masked || '', c.label || '')}>配置</button>
    </div>`;
  }).join('');
  // Preserve keyboard focus during a status poll, but restore saved values
  // on explicit form reload even if only DOM checkbox properties changed.
  if (fill) vowifiInboxHtml.delete(list);
  setVowifiInboxHtml(list, html || '<p class="eu-note">尚无号码列表，请读取 SIM 2。</p>');
  onVowifiMultiChange();
}

async function readVowifiProfiles(unlock = false) {
  if (sim2Standby.protected || document.getElementById('vowifi-multi-enabled')?.disabled) return;
  if (unlock && (!vowifiStopped || !vowifiLastStatusObj.multi_blocked)) return;
  return withBusy(null, async () => {
    const view = await apiCall('euicc.overview', { slot: 2, force: true, no_reset: true });
    if (!view?.ok || normalizeEsimSlot(view.slot) !== 2 || view.profiles_ok === false || view.partial || !Array.isArray(view.profiles)) {
      return showToast(view?.error || '无法核对 SIM 2 号码，请稍后再试', false);
    }
    if (vowifiStatusRequest) await vowifiStatusRequest;
    if ((await loadVowifiStatus(false, true))?.error) return showToast('无法获取最新通信状态', false);
    if (!unlock) return showToast('已读取 SIM 2 号码');
    const active = view.profiles.filter(p => p.enabled);
    const line = vowifiCandidates.find(c => c.enabled && c.available && c.line_id === active[0]?.line_id);
    if (!vowifiStopped || !vowifiLastStatusObj.multi_blocked || active.length !== 1 || !line) {
      return showToast('请确认通信服务已停止，且 SIM 2 只启用了一个号码', false);
    }
    if (!confirm(`SIM 2 当前启用「${vowifiLineLabel(line)}」。\n确认号码正确并解除自动切换锁定？本操作不会启动服务。`)) return;
    const result = await apiCall('vowifi.multi_ack', { line_id: line.line_id, confirm: true });
    await loadVowifiStatus(false, true);
    showToast(result?.ok ? '已解除锁定' : result?.error || '解除结果不明确，请刷新核对', !!result?.ok);
  }, '读取中…', 'vowifi.read_profiles');
}

function networkIdentityLabel(identity) {
  if (identity === '23487') return '英国 Lebara（23487）';
  if (identity === '20404') return '荷兰 Vodafone（20404）';
  return '';
}

function vowifiNetworkHint(st) {
  const label = networkIdentityLabel(st.network_hint);
  return label ? `网关指向${label}，可手动检测在用卡核实身份` : '';
}

function renderVowifiLines() {
  const lines = vowifiLines();
  const hint = document.getElementById('vowifi-network-hint');
  if (hint) {
    hint.textContent = lines.length || vowifiStopped ? '' : vowifiNetworkHint(vowifiLastStatusObj);
    hint.classList.toggle('hidden', !hint.textContent);
  }
  const locked = vowifiLastStatusObj.multi_blocked === true;
  document.getElementById('vowifi-multi-lock')?.classList.toggle('hidden', !locked);
  const ack = document.getElementById('vowifi-multi-ack');
  if (ack) ack.disabled = sim2Standby.protected || !locked || !vowifiStopped;
  if (vowifiInboxData && isVowifiInboxVisible()) renderVowifiInboxCards(vowifiInboxData);
  for (const source of ['sms', 'call']) {
    document.getElementById(`vowifi-${source}-source`)?.classList.toggle('hidden', !usingVowifiLines());
    const select = document.getElementById(`vowifi-${source}-line`);
    if (!select) continue;
    const current = select.value;
    const options = lines.map(l => `<option value="${l.line_id}" ${source === 'sms' && !isImsRegistered(l) ? 'disabled' : ''}>${escapeHtml(vowifiLineLabel(l))}${isImsRegistered(l) ? '' : ' · 未注册'}</option>`);
    setVowifiInboxHtml(select, '<option value="">请选择号码</option>' + options.join(''));
    select.value = lines.some(l => l.line_id === current) ? current : '';
  }
  const box = document.getElementById('vowifi-lines');
  if (!box) return;
  box.classList.toggle('hidden', !lines.length);
  const inCall = lines.some(l => l.active_call);
  const rows = lines.map(line => {
    const network = vowifiNetworkHint(line);
    const call = line.voice_call_active ? '录音中' : line.active_call?.state === 'ringing' ? '响铃中' : line.active_call ? '通话中' : '';
    const state = isImsRegistered(line) ? '已注册' : (line.state_label || '未注册');
    const error = line.last_error ? `<p class="text-amber-300 text-xs">${escapeHtml(line.last_error)}</p>` : '';
    const action = line.voice_call_active && line.active_call?.call_id
      ? `<button type="button" class="eu-action eu-danger" data-action="endVowifiRecording" ${dataArgs(line.line_id, line.active_call.call_id)}>结束录音</button>`
      : `<button type="button" class="eu-action" data-action="controlVowifiService" ${dataArgs('reregister', line.line_id)} ${inCall || locked ? 'disabled' : ''}>重连</button>`;
    return `<div class="eu-row border-t border-slate-800 pt-3">
      <div class="flex-1"><strong>${escapeHtml(vowifiLineLabel(line))}</strong>
        <p class="eu-note">${escapeHtml(line.carrier || '')} <span class="${isImsRegistered(line) ? 'text-emerald-300' : 'text-amber-300'}">${escapeHtml(state)}</span> ${call}</p>
        ${network ? `<p class="eu-note">${escapeHtml(network)}</p>` : ''}${error}
      </div>
      <button type="button" class="eu-action" data-action="openCardVowifiConfig" ${dataArgs(line.line_id, line.iccid_masked || '', '')}>配置</button>
      <button type="button" class="eu-action" data-action="openCardInbox" ${dataArgs(line.line_id, line.line_id)}>短信</button>
      ${action}
    </div>`;
  }).join('');
  setVowifiInboxHtml(box, `<div class="eu-row"><h3 class="eu-title">多号码待机</h3><span>${lines.filter(isImsRegistered).length} / ${lines.length} 已注册</span></div>${rows}`);
}

function selectedEsimPhone() {
  const info = esimOverviewCache;
  if (!info || info.profiles_ok === false || normalizeEsimSlot(info.slot) !== getSelectedEsimSlot()) return '';
  const enabled = Array.isArray(info.profiles) ? info.profiles.filter(p => p.enabled) : [];
  if (enabled.length !== 1) return '';
  const profile = enabled[0];
  const ims = vowifiLastStatusObj;
  if (isImsRegistered(ims) && normalizeEsimSlot(ims.slot) === getSelectedEsimSlot() && uniqueEsimMask(info.profiles, profile) &&
      profile.iccid_masked === ims.iccid_masked && String(ims.msisdn || '').trim()) {
    return String(ims.msisdn).trim();
  }
  return String(profile.phone || '').trim();
}

function renderSelectedEsimPhone() {
  const button = document.getElementById('esim-hero-msisdn');
  if (!button) return;
  const number = selectedEsimPhone();
  button.textContent = number;
  button.classList.toggle('hidden', !number);
}

function copyHeroVowifiMsisdn() {
  const number = selectedEsimPhone();
  if (number) copyToClipboard(number, '本机号码');
}

async function openCardInbox(cardKeyOrName, lineID = '') {
  if (!isEsimWorkspaceVisible()) await switchTab('esim');
  const outcome = await switchEsimSubtab('inbox');
  if (outcome?.error || !isVowifiInboxVisible()) return;
  const cards = vowifiInboxCards(vowifiInboxData);
  const needle = String(cardKeyOrName || '').trim();
  // A masked ICCID cannot disambiguate two different profiles.
  const exact = isVowifiLineID(lineID) ? cards.filter(c => c.line_id === lineID || c.key === lineID) : [];
  const legacy = cards.filter(c => !lineID || !c.line_id);
  const matches = exact.length ? exact : legacy.filter(c => c.key === needle || c.iccid_masked === needle);
  const labels = matches.length ? matches : legacy.filter(c => c.label === needle);
  const hit = labels.length === 1 ? labels[0] : null;
  const cardSel = document.getElementById('vowifi-inbox-card');
  if (!cardSel) return;
  const key = hit?.key || '';
  const sender = document.getElementById('vowifi-sms-line');
  if (sender) sender.value = key === lineID && vowifiLines().some(l => l.line_id === key && isImsRegistered(l)) ? key : '';
  if (cardSel.value !== key) {
    cardSel.value = key;
    await loadVowifiMessages(false);
  }
  if (needle && !hit) showToast('未找到唯一匹配的卡片，已取消卡片筛选');
}

function stopVowifiPolling() {
  clearEsimSwrTimer();
  stopManagedPoll('vowifi_status');
  stopManagedPoll('vowifi_inbox');
  if (!esimOpModalState.open) stopEsimOpModalTimers();
}

function isVowifiVisible() {
  const pVo = document.getElementById('esim-subpanel-vowifi');
  return Boolean(isEsimWorkspaceVisible() && pVo && !pVo.classList.contains('hidden'));
}

function isVowifiInboxVisible() {
  const pIn = document.getElementById('esim-subpanel-inbox');
  return Boolean(isEsimWorkspaceVisible() && pIn && !pIn.classList.contains('hidden'));
}

function syncVowifiPolling(stateStr) {
  const activeStates = new Set(['starting', 'waiting_sim', 'suspended_sim_active', 'entitlement_check', 'probing', 'ike_connecting', 'ims_registering', 'registered', 'backoff_wait', 'profile_blocked']);
  const running = activeStates.has(stateStr) || (usingVowifiLines() && !vowifiStopped);
  if (isVowifiVisible() && running) {
    startManagedPoll('vowifi_status', async () => {
      if (!isVowifiVisible()) return { stop: true };
      return loadVowifiStatus(false, true);
    }, vowifiLastStatusObj.active_call ? 1000 : 4000, { maxErrors: 12 });
  } else {
    stopManagedPoll('vowifi_status');
  }

  if (isVowifiInboxVisible() && (stateStr === 'registered' || (usingVowifiLines() && running))) {
    startManagedPoll('vowifi_inbox', async () => {
      if (!isVowifiInboxVisible()) return { stop: true };
      if (usingVowifiLines()) await loadVowifiStatus(false, true);
      return loadVowifiMessages(false);
    }, 6000, { maxErrors: 12 });
  } else {
    stopManagedPoll('vowifi_inbox');
  }
}

async function loadVowifiStatus(forceFormSync = false, skipFormFill = false) {
  if (!vowifiStatusRequest) {
    vowifiStandbyRevision = sim2Standby.revision;
    vowifiStatusWriteSeq = vowifiActiveWrites > 0 ? -1 : vowifiPolicyWriteSeq;
    vowifiStatusRequest = apiCall('vowifi.status', {}).finally(() => { vowifiStatusRequest = null; });
  }
  const revision = vowifiStandbyRevision;
  const startWriteSeq = vowifiStatusWriteSeq;
  const res = await vowifiStatusRequest;
  if (!res || !res.ok) return { error: true };
  if (vowifiActiveWrites > 0 || startWriteSeq < 0 || startWriteSeq !== vowifiPolicyWriteSeq) return {};
  renderVowifiStatus(res, forceFormSync || !vowifiConfigLoaded, skipFormFill, revision);
}

const registrationReasons = new Map([
  ['authorization','运营商拒绝 Wi-Fi Calling 授权（9003）'],
  ['pdn_rejected','运营商拒绝建立 IMS PDN（8192）'],
  ['dns','网关域名解析失败'], ['entitlement','运营商资格检查失败'],
  ['sip','IMS 信令拒绝'], ['sim','SIM 或设备身份读取异常'],
  ['tunnel','运营商隧道异常'], ['network','网络连接失败'],
  ['timeout','注册或连接超时'], ['other','会话异常']
]);

// Build the report from a strict allowlist. Neither raw events nor operator
// messages are safe to export, even if their obvious identifiers are masked.
function vowifiDiagnostics(st) {
  const r = st.registration || {};
  const count = n => Number.isSafeInteger(n) && n >= 0 && n <= 0xffffffff ? n : 0;
  const states = ['stopped','registered','starting','suspended_sim_active','entitlement_check',
    'ike_connecting','ims_registering','backoff_wait','profile_blocked','error'];
  return {
    state: states.includes(st.state) ? st.state : 'unknown',
    registered: st.registered === true,
    active_call: !!st.active_call,
    attempts: count(r.attempts), reconnects: count(r.reconnects),
    last_success: count(r.last_success), last_failure: count(r.last_failure),
    failure_kind: registrationReasons.has(r.failure_kind) ? r.failure_kind : null
  };
}

function exportVowifiDiagnostics() {
  if (!vowifiLastStatusObj.state) return showToast('请先读取通信服务状态', false);
  const report = vowifiDiagnostics(vowifiLastStatusObj);
  const blob = new Blob([JSON.stringify(report, null, 2)], { type: 'application/json' });
  const link = document.createElement('a');
  link.href = URL.createObjectURL(blob);
  link.download = 'wifi-calling-diagnostics.json';
  document.body.appendChild(link);
  link.click();
  link.remove();
  setTimeout(() => URL.revokeObjectURL(link.href), 1000);
}

function standbyStartBlock() {
  if (!sim2Standby.protected) return '';
  if (!sim2Standby.active) return '双待设置待生效。暂缓启动 Wi-Fi 通话，切号后不会自动启动。';
  if (sim2Standby.info.state !== 'ready') return '副卡未就绪，暂时不能启动 Wi-Fi 通话。请在网络页检查双待状态。';
  return '';
}

function renderVowifiStatus(res, fillForm = false, skipFormFill = false, revision = sim2Standby.revision) {
  const priorLock = sim2Standby.protected;
  const priorActive = sim2Standby.active;
  sim2Standby.update(res.sim2_standby, revision);
  if (priorLock !== sim2Standby.protected || priorActive !== sim2Standby.active) renderEsimStandbyProtection();
  const hint = document.getElementById('vowifi-standby-hint');
  if (hint) {
    hint.classList.toggle('hidden', !sim2Standby.protected);
    hint.textContent = standbyStartBlock() || (sim2Standby.info.ims_held
      ? '双待期间仅支持单号。已暂缓 Wi-Fi 通话自启，请确认当前号码已激活后手动启动。授权仅本次开机有效。'
      : '双待期间仅支持单号，启动授权仅本次开机有效。');
  }
  const st = res.status || {};
  const diag = vowifiDiagnostics(st);
  const formatTime = ts => ts ? new Date(ts * 1000).toLocaleString('zh-CN', { hour12: false }) : '—';
  const last = document.getElementById('vowifi-registered-at');
  if (last) last.textContent = formatTime(diag.last_success);
  const stats = document.getElementById('vowifi-registration-stats');
  if (stats) stats.textContent = st.registration ? `会话尝试 ${diag.attempts} 次 · 重连成功 ${diag.reconnects} 次` : '—';
  const reason = document.getElementById('vowifi-last-failure');
  if (reason) reason.textContent = diag.last_failure
    ? `最近异常 · ${formatTime(diag.last_failure)} · ${registrationReasons.get(diag.failure_kind) || '会话异常'}`
    : '本次运行暂无注册失败记录';
  const cfg = res.config || {};
  if (Boolean(vowifiLastStatusObj.active_call) !== Boolean(st.active_call)) stopManagedPoll('vowifi_status');
  vowifiLastStatusObj = st;
  vowifiLastConfigObj = cfg;
  window.vowifiLastConfigObj = cfg;
  const presets = Array.isArray(res.presets) ? res.presets : [];
  if (presets.length) vowifiPresetsCache = presets;
  const policies = cfg.card_policies && typeof cfg.card_policies === 'object' ? cfg.card_policies : {};
  const policiesChanged = JSON.stringify(policies) !== JSON.stringify(vowifiPoliciesCache);
  vowifiPoliciesCache = policies;

  const pill = document.getElementById('vowifi-state-pill');
  const state = String(st.state || 'stopped');
  vowifiStopped = typeof res.service_active === 'boolean' ? !res.service_active : state === 'stopped';
  renderVowifiProfiles(res, fillForm && !skipFormFill && normalizeEsimSlot(cfg.slot));
  renderVowifiLines();
  const lines = vowifiLines();
  const rawStLines = Array.isArray(st.lines) ? st.lines : [];
  const sigVal = v => (v === undefined ? 0 : [v]);
  const liveSig = JSON.stringify({
    stopped: vowifiStopped,
    slot: normalizeEsimSlot(st.slot) || normalizeEsimSlot(cfg.slot),
    multi: sigVal(cfg.multi_enabled),
    state: sigVal(st.state),
    registered: isImsRegistered(st),
    line_id: sigVal(st.line_id),
    iccid_masked: sigVal(st.iccid_masked),
    state_label: sigVal(st.state_label),
    route_mode: sigVal(st.route_mode),
    lines_shape: Array.isArray(st.lines) ? (rawStLines.length > 0 ? 'nonempty' : 'empty') : (st.lines === undefined ? 'undef' : 'bad'),
    lines: rawStLines.map(l => [
      sigVal(l?.line_id),
      sigVal(l?.iccid_masked),
      sigVal(l?.state),
      isImsRegistered(l || {}),
      sigVal(l?.state_label),
      sigVal(l?.route_mode),
    ]),
    candMasks: vowifiCandidates.map(c => [sigVal(c.line_id), sigVal(c.iccid_masked)]),
  });
  const liveChanged = liveSig !== vowifiOverviewLiveSig;
  vowifiOverviewLiveSig = liveSig;
  const online = lines.filter(isImsRegistered).length;
  const registered = lines.length ? online > 0 : isImsRegistered(st);
  const label = st.state_label || state;

  let badgeCls = 'bg-slate-800 text-slate-400 border-slate-700';
  let badgeText = '未启动';
  if (registered) {
    badgeCls = 'bg-emerald-500/20 text-emerald-300 border-emerald-500/40';
    badgeText = '已在线';
  } else if (state !== 'stopped') {
    badgeCls = 'bg-amber-500/20 text-amber-300 border-amber-500/40';
    badgeText = state === 'waiting_sim' ? '待写卡' : '连接中';
  }
  if (pill) {
    pill.className = `px-2.5 py-0.5 rounded-full text-[11px] font-mono border ${badgeCls}`;
    pill.textContent = st.engine === 'ims-go' ? `${label} · ims-go` : label;
  }

  const heroVoPill = document.getElementById('esim-hero-vowifi-pill');
  if (heroVoPill) {
    heroVoPill.className = `px-2 py-0.5 rounded-lg border font-mono transition ${badgeCls}`;
    heroVoPill.textContent = lines.length ? `Wi-Fi 通话 · ${online}/${lines.length} 已注册` : `Wi-Fi 通话 · ${badgeText}`;
  }
  renderSelectedEsimPhone();
  const account = document.getElementById('eu-ims-account');
  if (account) {
    const slot = normalizeEsimSlot(st.slot);
    account.innerText = [slot ? `通信卡槽 SIM ${slot}` : '通信卡槽未确认', lines.length ? `${online}/${lines.length} 已注册` : registered && st.msisdn].filter(Boolean).join(' · ');
  }
  const policy = document.getElementById('eu-live-policy');
  if (policy) policy.textContent = ({ manual: '手动接听', otp_window: '仅接听窗口内', auto_answer: '自动接听并录音', reject: '默认拒接' })[cfg.call_mode] || '未设置';
  const stopped = vowifiStopped;
  document.getElementById('btn-vowifi-start')?.classList.toggle('hidden', !stopped);
  document.getElementById('btn-vowifi-stop')?.classList.toggle('hidden', stopped);
  document.getElementById('btn-vowifi-rereg')?.classList.toggle('hidden', stopped);
  const rereg = document.getElementById('btn-vowifi-rereg');
  if (rereg) {
    rereg.textContent = lines.length ? '全部重新注册' : '重新注册';
    rereg.disabled = !!st.multi_blocked || lines.some(l => l.active_call);
  }
  document.getElementById('vowifi-call-dtmf')?.closest?.('.eu-dtmf')?.classList.toggle('hidden', !st.active_call);
  const sendHintEl = document.getElementById('vowifi-inbox-send-hint');
  if (sendHintEl) {
    sendHintEl.textContent = usingVowifiLines() && !lines.length
      ? '多号码待机尚未运行，请在「通话」页检查通信服务。'
      : usingVowifiLines()
      ? '按发件号码单独提交。结果不明确时，再次点击仅查询原发送状态。'
      : registered
      ? `通过 Wi-Fi 通话发送 · ${st.msisdn || st.carrier || '已注册'}`
      : '发送短信前，请先在「通话」中启动服务并完成注册。';
  }

  const presetObj = vowifiPresetsCache.find(p => p.id === (cfg.preset || st.preset)) || vowifiPresetsCache[0];
  const carrierBadge = document.getElementById('vowifi-carrier-badge');
  if (carrierBadge) {
    carrierBadge.textContent = lines.length ? '按号码分别注册' : st.carrier || presetObj?.name || '待识别';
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
  if (regSub) regSub.textContent = registered ? 'IMS 已注册 (SMS-over-IP 就绪)' : '未注册';

  const msisdnEl = document.getElementById('vowifi-msisdn');
  if (msisdnEl) msisdnEl.textContent = lines.length ? `${online} / ${lines.length}` : (registered && st.msisdn) || '--';
  const updEl = document.getElementById('vowifi-updated-at');
  if (updEl) updEl.textContent = st.updated_at ? `更新: ${st.updated_at}` : '--';

  const autostartChk = document.getElementById('vowifi-autostart-chk');
  if (autostartChk && fillForm && !skipFormFill && normalizeEsimSlot(cfg.slot)) autostartChk.checked = Boolean(res.service_enabled);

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
  const capabilities = new Set(st.capabilities || []);
  const unified = capabilities.has('call_id');
  const canRecord = st.engine !== 'ims-go' || capabilities.has('voice_record');
  if (igHint) {
    igHint.textContent = !unified
      ? (state === 'stopped' ? '启动 Wi-Fi Calling 后可查看通信服务状态。' : '当前服务未提供新版通话控制，请完成通信服务升级。')
      : '接听来电需启用手动接听。仅在连接网页语音后使用麦克风。';
  }
  const modeSelect = document.getElementById('vowifi-call-mode');
  if (modeSelect) {
    for (const opt of modeSelect.options || []) {
      opt.disabled = opt.value === 'manual' ? !unified : (opt.value !== 'reject' && !canRecord);
    }
  }
  for (const button of document.querySelectorAll('[data-action="controlVowifiCall"]')) {
    const action = button.dataset.arg;
    const active = st.active_call;
    const ringing = active?.direction === 'incoming' && active.state === 'ringing';
    button.disabled = !unified || !registered || (action === 'dial' ? Boolean(active)
      : !active || (['answer', 'reject'].includes(action) && (!ringing || st.voice_call_active))
        || (action === 'dtmf' && !['active', 'confirmed'].includes(active.state)));
  }
  syncVowifiAudio(st);
  const ts43Badge = document.getElementById('vowifi-ts43-files-badge');
  if (ts43Badge) {
    ts43Badge.textContent = `ims.json: ${ig.has_ims_json ? '✓' : '✗'} · wfc.json: ${ig.has_wfc_json ? '✓' : '✗'}`;
  }
  const callStEl = document.getElementById('vowifi-call-state');
  if (callStEl) {
    const ac = st.active_call;
    if (ac && ac.state) {
      const peer = ac.from || ac.to || '对方';
      const line = lines.find(l => l.line_id === ac.line_id);
      callStEl.textContent = `${line ? vowifiLineLabel(line) + ' · ' : ''}${ac.direction === 'incoming' ? '来电' : '去电'} ${peer} · ${ac.state}`;
      callStEl.className = 'px-2 py-0.5 rounded text-[10px] font-mono bg-amber-500/20 text-amber-300 border border-amber-500/40 font-bold';
    } else {
      callStEl.textContent = '空闲';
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
        return `<div class="${cls} break-all">[${escapeHtml((ev.time || '').slice(11) || '--')}] ${escapeHtml(ev.msg || '')}</div>`;
      }).join('');
    }
  }

  // Render probe state if present
  if (res.probe) {
    renderVowifiProbeState(res.probe);
  }

  // Populate preset dropdown & global/card form fields on initial load or explicit refresh
  if (fillForm && !skipFormFill && normalizeEsimSlot(cfg.slot)) {
    const setVal = (id, v) => { const el = document.getElementById(id); if (el) el.value = v ?? ''; };
    const setChk = (id, v) => { const el = document.getElementById(id); if (el) el.checked = Boolean(v); };

    const passEl = document.getElementById('vowifi-socks5-pass');
    if (passEl) {
      passEl.value = '';
      passEl.placeholder = cfg.socks5_pass_set ? '已保存（留空保持不变）' : '输入新密码或留空';
    }
    setChk('vowifi-clear-socks5-pass', false);
    setVal('vowifi-slot', String(cfg.slot || 2));
    setVal('vowifi-reject-code', String(cfg.reject_code || 486));
    setChk('vowifi-subscribe-reg', cfg.subscribe_reg !== false);
    setChk('vowifi-push-sms', cfg.push_sms !== false);
    setChk('vowifi-push-calls', cfg.push_calls !== false);
    setChk('fwd-vowifi-push-sms', cfg.push_sms !== false);
    setChk('fwd-vowifi-push-calls', cfg.push_calls !== false);
    const callModeVal = cfg.call_mode || 'reject';
    if (cfg.call_mode_migrated) showToast('旧版来电设置已按拒接处理，如需接听录音请明确选择模式并保存。', false);
    setVal('vowifi-call-mode', callModeVal);
    setVal('vowifi-voice-max-duration', cfg.voice_max_duration || 35);
    setVal('vowifi-voice-silence-hangup', cfg.voice_silence_hangup !== undefined ? cfg.voice_silence_hangup : 5);
    setVal('vowifi-voice-auto-dtmf', cfg.voice_auto_dtmf || '');
    setVal('vowifi-voice-auto-dtmf-delay', cfg.voice_auto_dtmf_delay || 3);
    setVal('vowifi-voice-whitelist', cfg.voice_whitelist || '');
    setChk('vowifi-voice-auto-disarm', cfg.voice_auto_disarm !== false);
    setChk('vowifi-gemini-enabled', cfg.gemini_enabled === true);
    const gKeyEl = document.getElementById('vowifi-gemini-api-key');
    if (gKeyEl) {
      gKeyEl.value = '';
      gKeyEl.placeholder = cfg.gemini_api_key_set
        ? `已保存 (${cfg.gemini_api_key_preview || '****'})，留空保持不变`
        : '输入 Gemini API Key (AIza...)';
    }
    setChk('vowifi-gemini-clear-key', false);
    setVal('vowifi-gemini-model', cfg.gemini_model || 'gemini-2.5-flash');
    setVal('vowifi-gemini-api-base', cfg.gemini_api_base || 'https://generativelanguage.googleapis.com');
    const langPresets = ['简体中文', '繁體中文', 'English', '日本語', '한국어', 'none'];
    const tLang = String(cfg.gemini_target_lang || '简体中文');
    if (langPresets.includes(tLang)) {
      setVal('vowifi-gemini-target-lang', tLang);
      setVal('vowifi-gemini-custom-lang', '');
    } else {
      setVal('vowifi-gemini-target-lang', 'custom');
      setVal('vowifi-gemini-custom-lang', tLang);
    }
    onVowifiTargetLangChange();
    bindVowifiCardDirtyTracking();
    bindVowifiGlobalDirtyTracking();

    const targets = vowifiCardTargets();
    const initialLoad = !vowifiSelectedCardTarget;
    const matchedTarget = !initialLoad ? findVowifiCardTarget(vowifiSelectedCardTarget) : null;
    if (initialLoad) {
      const preferredTarget = targets.find(t => !t.is_default && t.enabled)
        || targets.find(t => !t.is_default)
        || targets[targets.length - 1];
      vowifiSelectedCardTarget = preferredTarget ? preferredTarget.id : '__default__';
      fillVowifiCardForm(preferredTarget || findVowifiCardTarget(vowifiSelectedCardTarget));
    } else if (matchedTarget) {
      vowifiSelectedCardTarget = matchedTarget.id;
      if (!vowifiConfigLoaded || !vowifiCardFormDirty) {
        fillVowifiCardForm(matchedTarget);
      }
    } else {
      vowifiSelectedCardTarget = '__missing__';
    }

    vowifiConfigLoaded = true;
    for (const button of document.querySelectorAll('#btn-vowifi-start, [data-action="saveVowifiConfig"]')) {
      button.disabled = false;
    }
  }
  const startButton = document.getElementById('btn-vowifi-start');
  if (startButton) startButton.disabled = !vowifiConfigLoaded || Boolean(standbyStartBlock());
  const armBadge = document.getElementById('vowifi-voice-arm-badge');
  const armBtn = document.getElementById('btn-vowifi-voice-arm');
  const disarmBtn = document.getElementById('btn-vowifi-voice-disarm');
  const remSec = Math.max(0, Number(st.voice_otp_remaining_sec || 0));
  const isArmed = Boolean(st.voice_otp_armed) && remSec > 0;
  const voiceActive = Boolean(st.voice_call_active) || lines.some(l => l.voice_call_active);
  if (armBadge) {
    if (voiceActive) {
      armBadge.className = 'px-2.5 py-0.5 rounded-full text-[10px] font-mono bg-amber-500/20 text-amber-300 border border-amber-500/40 animate-pulse';
      armBadge.textContent = '正在接听录音中...';
    } else if (isArmed) {
      const mm = Math.floor(remSec / 60);
      const ss = String(remSec % 60).padStart(2, '0');
      armBadge.className = 'px-2.5 py-0.5 rounded-full text-[10px] font-mono bg-emerald-500/20 text-emerald-300 border border-emerald-500/40 font-bold';
      armBadge.textContent = `接听窗口开启 (${mm}:${ss})`;
    } else if ((cfg.call_mode || '') === 'auto_answer') {
      armBadge.className = 'px-2.5 py-0.5 rounded-full text-[10px] font-mono bg-cyan-500/15 text-cyan-300 border border-cyan-500/35';
      armBadge.textContent = '全天候自动接听';
    } else {
      armBadge.className = 'px-2.5 py-0.5 rounded-full text-[10px] font-mono bg-slate-800 text-slate-400 border border-slate-700';
      armBadge.textContent = !canRecord ? '当前服务不支持录音' : cfg.call_mode === 'manual' ? '手动接听' : '默认拒接';
    }
  }
  if (armBtn) armBtn.classList.toggle('hidden', isArmed || !canRecord);
  if (disarmBtn) {
    disarmBtn.classList.toggle('hidden', !isArmed);
    disarmBtn.textContent = lines.length ? '关闭全部临时窗口' : '关闭接听窗口';
  }
  if (vowifiSelectedCardTarget && vowifiSelectedCardTarget !== '__missing__' && !findVowifiCardTarget(vowifiSelectedCardTarget)) {
    vowifiSelectedCardTarget = '__missing__';
  }
  renderVowifiCardPolicies(vowifiPoliciesCache);
  if ((policiesChanged || liveChanged) && esimOverviewCache) renderEsimOverview(esimOverviewCache);
  syncVowifiSaveCardButtons();

  syncVowifiPolling(state);
}

function isVowifiCardTargetSaveable(target) {
  if (!target) return false;
  if (target.is_default) return true;
  return Boolean(isVowifiLineID(target.line_id) || target.policy_key);
}

function markVowifiCardDirty() {
  vowifiCardFormDirty = true;
  vowifiCardEditGen++;
}

const VOWIFI_GLOBAL_FIELD_IDS = new Set([
  'vowifi-autostart-chk', 'vowifi-push-sms', 'vowifi-push-calls', 'vowifi-call-mode',
  'vowifi-reject-code', 'vowifi-slot', 'vowifi-socks5-pass', 'vowifi-clear-socks5-pass',
  'vowifi-subscribe-reg', 'vowifi-voice-max-duration', 'vowifi-voice-silence-hangup',
  'vowifi-voice-auto-dtmf', 'vowifi-voice-auto-dtmf-delay', 'vowifi-voice-whitelist',
  'vowifi-voice-auto-disarm', 'vowifi-gemini-enabled', 'vowifi-gemini-api-key',
  'vowifi-gemini-clear-key', 'vowifi-gemini-model', 'vowifi-gemini-target-lang',
  'vowifi-gemini-custom-lang', 'vowifi-gemini-api-base', 'vowifi-multi-enabled',
  'vowifi-busy-call-mode',
]);

function markVowifiGlobalDirty() {
  vowifiGlobalEditGen++;
}

function bindVowifiGlobalDirtyTracking() {
  if (vowifiGlobalDirtyBound) return;
  const subpanel = document.getElementById('esim-subpanel-vowifi');
  if (!subpanel || typeof subpanel.addEventListener !== 'function') return;
  vowifiGlobalDirtyBound = true;
  const onEdit = ev => {
    const target = ev?.target;
    const id = target?.id || '';
    if (VOWIFI_GLOBAL_FIELD_IDS.has(id) || target?.closest?.('#vowifi-multi-profiles')) {
      markVowifiGlobalDirty();
    }
  };
  subpanel.addEventListener('input', onEdit);
  subpanel.addEventListener('change', onEdit);
}

function bindVowifiCardDirtyTracking() {
  if (vowifiCardDirtyBound) return;
  const panel = document.getElementById('vowifi-card-settings');
  if (!panel || typeof panel.addEventListener !== 'function') return;
  vowifiCardDirtyBound = true;
  const onEdit = ev => {
    const id = ev?.target?.id || '';
    if (id.startsWith('vowifi-')) markVowifiCardDirty();
  };
  panel.addEventListener('input', onEdit);
  panel.addEventListener('change', onEdit);
}

function syncVowifiSaveCardButtons() {
  const target = findVowifiCardTarget(vowifiSelectedCardTarget);
  const saveable = isVowifiCardTargetSaveable(target);
  const blocked = !vowifiConfigLoaded || !saveable;
  const reason = !vowifiConfigLoaded ? '' : !target
    ? '当前所选卡片已失效，请重新选择卡片或读取 SIM 2 号码'
    : !saveable ? '所选卡片缺少唯一标识，请先点击「读取 SIM 2 号码」' : '';
  for (const button of document.querySelectorAll('[data-action="saveCurrentVowifiPolicy"]')) {
    button.disabled = blocked;
    button.title = reason;
  }
}

function isVowifiMaskAmbiguous(mask) {
  if (!mask) return false;
  const lineIds = new Set();
  let unkeyedCount = 0;
  if (esimOverviewCache && esimOverviewCache.profiles_ok !== false && normalizeEsimSlot(esimOverviewCache.slot) === 2 && Array.isArray(esimOverviewCache.profiles)) {
    for (const p of esimOverviewCache.profiles) {
      if (!p || p.iccid_masked !== mask) continue;
      if (isVowifiLineID(p.line_id)) lineIds.add(p.line_id);
      else unkeyedCount++;
    }
  }
  for (const c of vowifiCandidates || []) {
    if (!c || c.iccid_masked !== mask) continue;
    if (isVowifiLineID(c.line_id)) lineIds.add(c.line_id);
    else unkeyedCount++;
  }
  for (const [k, pol] of Object.entries(vowifiPoliciesCache || {})) {
    if (k !== mask && pol?.iccid_masked !== mask) continue;
    if (isVowifiLineID(pol?.line_id)) lineIds.add(pol.line_id);
  }
  return lineIds.size + unkeyedCount > 1;
}

function vowifiCardTargets() {
  const cards = [];
  const byLine = new Map();
  for (const c of vowifiCandidates || []) {
    if (!c || !isVowifiLineID(c.line_id)) continue;
    const item = {
      id: c.line_id,
      line_id: c.line_id,
      iccid_masked: c.iccid_masked || '',
      label: c.label || c.iccid_masked || 'eSIM 号码',
      phone: c.phone || '',
      enabled: Boolean(c.enabled),
      available: c.available !== false,
      policy_key: '',
      policy: null,
      is_default: false,
    };
    cards.push(item);
    byLine.set(item.line_id, item);
  }
  if (esimOverviewCache && esimOverviewCache.profiles_ok !== false && normalizeEsimSlot(esimOverviewCache.slot) === 2 && Array.isArray(esimOverviewCache.profiles)) {
    const ovProfiles = esimOverviewCache.profiles;
    for (const p of ovProfiles) {
      if (!p) continue;
      const rawLid = String(p.line_id || '').trim();
      const lid = isVowifiLineID(rawLid) ? rawLid : '';
      if (rawLid && !lid) continue;
      const mask = p.iccid_masked || '';
      const title = p.nickname || p.provider || p.profile_name || mask || 'eSIM 号码';
      let item = lid ? byLine.get(lid) : null;
      if (!item && !lid && mask && uniqueEsimMask(ovProfiles, p) && !isVowifiMaskAmbiguous(mask)) {
        const sameMaskCards = cards.filter(c => c.iccid_masked === mask);
        if (sameMaskCards.length === 1 && !sameMaskCards[0].line_id) item = sameMaskCards[0];
      }
      if (item) {
        if (!item.label && title) item.label = title;
        if (!item.phone && p.phone) item.phone = p.phone;
        if (!item.iccid_masked && mask) item.iccid_masked = mask;
        if (p.enabled) item.enabled = true;
      } else if (lid || (mask && uniqueEsimMask(ovProfiles, p) && !isVowifiMaskAmbiguous(mask))) {
        const created = {
          id: lid || `mask:${mask}`,
          line_id: lid,
          iccid_masked: mask,
          label: title,
          phone: p.phone || '',
          enabled: Boolean(p.enabled),
          available: true,
          policy_key: '',
          policy: null,
          is_default: false,
        };
        cards.push(created);
        if (lid) byLine.set(lid, created);
      }
    }
  }
  for (const [key, pol] of Object.entries(vowifiPoliciesCache || {})) {
    if (!pol || typeof pol !== 'object') continue;
    const rawPolLid = String(pol.line_id || '').trim();
    const polHasLine = isVowifiLineID(rawPolLid);
    if (rawPolLid && !polHasLine) continue;
    let item = polHasLine ? byLine.get(rawPolLid) : null;
    if (!item && !polHasLine && !isVowifiMaskAmbiguous(key)) {
      const sameMaskAll = cards.filter(c => c.iccid_masked && c.iccid_masked === key);
      if (sameMaskAll.length === 1 && !sameMaskAll[0].policy_key && !sameMaskAll[0].line_id) {
        item = sameMaskAll[0];
      }
    }
    if (item) {
      item.policy_key = key;
      item.policy = pol;
      if (pol.label && (!item.label || item.label === item.iccid_masked || item.label === 'eSIM 号码')) item.label = pol.label;
      if (!item.phone && pol.phone) item.phone = pol.phone;
    } else {
      const lid = polHasLine ? rawPolLid : '';
      const extra = {
        id: lid || `key:${key}`,
        line_id: lid,
        iccid_masked: key,
        label: pol.label || key,
        phone: pol.phone || '',
        enabled: false,
        available: false,
        policy_key: key,
        policy: pol,
        is_default: false,
      };
      cards.push(extra);
      if (lid) byLine.set(lid, extra);
    }
  }
  cards.push({
    id: '__default__',
    line_id: '',
    iccid_masked: '',
    label: '默认兜底模板',
    phone: '',
    enabled: false,
    available: true,
    policy_key: '',
    policy: null,
    is_default: true,
  });
  return cards;
}

function findVowifiCardTarget(targetId) {
  const targets = vowifiCardTargets();
  if (targetId === '__default__') {
    return targets[targets.length - 1];
  }
  if (!targetId) {
    return null;
  }
  return targets.find(t => (
    t.id === targetId
    || (t.line_id && t.line_id === targetId)
    || (t.policy_key && (t.policy_key === targetId || `key:${t.policy_key}` === targetId))
  )) || null;
}

function populateVowifiPresetOptions(selectedPreset) {
  const sel = document.getElementById('vowifi-preset-select');
  const val = selectedPreset || 'vodafone_nl';
  if (sel && vowifiPresetsCache.length) {
    sel.innerHTML = vowifiPresetsCache.map(p => (
      `<option value="${escapeHtml(p.id)}">${escapeHtml(`${p.flag || '🌐'} ${p.name}${p.mcc ? ` (${p.mcc}${p.mnc})` : ''}${p.external ? ' [外部]' : ''}`)}</option>`
    )).join('');
  }
  if (sel) sel.value = val;
  const presetObj = vowifiPresetsCache.find(p => p.id === val) || vowifiPresetsCache[0];
  const notesEl = document.getElementById('vowifi-preset-notes');
  if (notesEl) notesEl.textContent = (presetObj && presetObj.notes) ? presetObj.notes : '';
  return presetObj?.id === val ? presetObj : null;
}

function vowifiPdnType(value) {
  const pdn = String(value || '').trim().toLowerCase();
  if (pdn === 'dual') return 'ipv4v6';
  return ['ipv4', 'ipv6', 'ipv4v6'].includes(pdn) ? pdn : 'auto';
}

function fillVowifiCardForm(target) {
  const t = target;
  if (!t) return;
  const cfg = vowifiLastConfigObj || {};
  const pol = !t.is_default ? t.policy : null;
  const src = pol ? { ...cfg, ...pol, auto_start_on_switch: pol.auto_start_on_switch === true } : cfg;
  const setVal = (id, v) => { const el = document.getElementById(id); if (el) el.value = v ?? ''; };
  const setChk = (id, v) => { const el = document.getElementById(id); if (el) el.checked = Boolean(v); };

  const preset = populateVowifiPresetOptions(src.preset || 'vodafone_nl');
  setVal('vowifi-route-mode', src.route_mode || 'auto');
  setVal('vowifi-socks5-host', src.socks5_host || '');
  setVal('vowifi-socks5-port', src.socks5_port || 1080);
  setVal('vowifi-socks5-user', src.socks5_user || '');
  setVal('vowifi-dh-group', String(src.dh_group || 14));
  setVal('vowifi-epdg-host', src.epdg_host || '');
  setVal('vowifi-ims-domain', src.ims_domain || '');
  setVal('vowifi-apn', src.apn || 'ims');
  setVal('vowifi-epdg-port', src.epdg_port || 500);
  setVal('vowifi-ip-family', src.ip_family || 'ipv4');
  const savedPdn = pol?.preset ? pol.pdn_type : src.pdn_type;
  setVal('vowifi-pdn-type', vowifiPdnType(savedPdn || preset?.pdn_type));
  setVal('vowifi-ipsec-3gpp', src.ipsec_3gpp || 'auto');
  setVal('vowifi-sip-transport', src.sip_transport || 'udp');
  setVal('vowifi-nat-keepalive', src.nat_keepalive || 25);
  setVal('vowifi-dpd-interval', src.dpd_interval || 120);
  setVal('vowifi-reg-expires', src.reg_expires || 3600);
  setVal('vowifi-smsc', src.smsc || '');
  setChk('vowifi-force-natt', src.force_natt !== false);
  setChk('vowifi-auto-start-on-switch', t.is_default ? cfg.auto_start_on_switch === true : Boolean(pol && pol.auto_start_on_switch));

  const passHint = document.getElementById('vowifi-card-socks5-pass-hint');
  if (passHint) {
    passHint.textContent = cfg.socks5_pass_set
      ? '共享代理密码：已保存（仅对已保存的代理地址与端口生效；可在下方「全局服务与来电策略」修改）'
      : '共享代理密码：未设置（如代理需要认证，请在下方「全局服务与来电策略」填写）';
  }
  const banner = document.getElementById('vowifi-card-target-banner');
  if (banner) {
    if (t.is_default) {
      banner.textContent = '当前编辑：默认兜底模板（未单独保存专属配置的卡将沿用此模板）';
    } else if (pol) {
      banner.textContent = `正在编辑「${t.label}」专属配置（已独立保存，不影响其他卡片或全局来电策略）`;
    } else {
      banner.textContent = `正在编辑「${t.label}」专属配置（尚未单独保存，当前预览默认模板，调整后点击下方保存即可独立生效）`;
    }
  }
  const saveBtn = document.getElementById('btn-vowifi-save-card');
  if (saveBtn) {
    saveBtn.textContent = t.is_default ? '保存默认兜底模板' : `保存「${t.label}」专属配置`;
  }
  const delBtn = document.getElementById('btn-vowifi-delete-card');
  if (delBtn) delBtn.classList.toggle('hidden', t.is_default || !t.policy_key);
  vowifiCardFormDirty = false;
  onVowifiRouteModeChange();
}

function selectVowifiCardTarget(targetId) {
  const target = findVowifiCardTarget(targetId);
  if (!target) {
    vowifiSelectedCardTarget = '__missing__';
    vowifiCardEditGen++;
    renderVowifiCardPolicies(vowifiPoliciesCache);
    syncVowifiSaveCardButtons();
    return;
  }
  vowifiSelectedCardTarget = target.id;
  vowifiCardEditGen++;
  renderVowifiCardPolicies(vowifiPoliciesCache);
  fillVowifiCardForm(target);
  syncVowifiSaveCardButtons();
}

async function openCardVowifiConfig(lineId, iccidMasked = '', _label = '') {
  const openSeq = ++vowifiOpenCardSeq;
  const startEditGen = vowifiCardEditGen;
  const staleOpen = () => openSeq !== vowifiOpenCardSeq || vowifiCardEditGen !== startEditGen;
  if (typeof isEsimWorkspaceVisible === 'function' && !isEsimWorkspaceVisible() && typeof switchTab === 'function') {
    await switchTab('esim');
    if (staleOpen()) return;
  }
  if (vowifiCurrentSubtab !== 'vowifi' && typeof switchEsimSubtab === 'function') {
    await switchEsimSubtab('vowifi');
    if (staleOpen()) return;
  }
  if (vowifiStatusRequest) {
    try { await vowifiStatusRequest; } catch (_) {}
    if (staleOpen()) return;
  }
  if (!vowifiConfigLoaded) {
    await loadVowifiStatus(true, false);
    if (staleOpen()) return;
  }
  const targets = vowifiCardTargets();
  const rawLineId = String(lineId || '').trim();
  const hasLineId = isVowifiLineID(rawLineId);
  let hit = null;
  if (rawLineId) {
    hit = hasLineId ? (targets.find(t => !t.is_default && t.line_id === rawLineId) || null) : null;
  } else if (iccidMasked && !isVowifiMaskAmbiguous(iccidMasked)) {
    const sameMask = targets.filter(t => !t.is_default && !t.line_id && (t.policy_key === iccidMasked || t.iccid_masked === iccidMasked));
    if (sameMask.length === 1) {
      hit = sameMask[0];
    }
  }
  const panel = document.getElementById('vowifi-card-settings');
  if (panel) panel.open = true;
  if (hit) {
    selectVowifiCardTarget(hit.id);
  } else {
    vowifiSelectedCardTarget = '__missing__';
    vowifiCardEditGen++;
    renderVowifiCardPolicies(vowifiPoliciesCache);
    syncVowifiSaveCardButtons();
    showToast('未能唯一识别目标卡片，请先读取 SIM 2 号码后手动选择', false);
  }
  panel?.scrollIntoView?.({ behavior: 'smooth', block: 'nearest' });
}

async function deleteSelectedVowifiPolicy() {
  const target = findVowifiCardTarget(vowifiSelectedCardTarget);
  if (target && !target.is_default && target.policy_key) {
    await deleteVowifiPolicy(target.policy_key);
  }
}

function renderVowifiCardPolicies(policies) {
  const box = document.getElementById('vowifi-card-policies-box');
  if (policies && typeof policies === 'object') vowifiPoliciesCache = policies;
  const targets = vowifiCardTargets();
  const realCards = targets.filter(t => !t.is_default);
  const configuredCount = realCards.filter(t => Boolean(t.policy)).length;
  const summaryEl = document.getElementById('vowifi-card-config-summary');
  if (summaryEl) {
    summaryEl.textContent = realCards.length
      ? `已独立配置 ${configuredCount} / ${realCards.length} 张卡`
      : `已保存 ${configuredCount} 张卡`;
  }
  const selectedTarget = findVowifiCardTarget(vowifiSelectedCardTarget);
  if (vowifiSelectedCardTarget && !selectedTarget) {
    const banner = document.getElementById('vowifi-card-target-banner');
    if (banner) {
      banner.textContent = '当前所选卡片已失效或无法唯一识别，请重新选择卡片或读取 SIM 2 号码后再保存';
    }
    const saveBtn = document.getElementById('btn-vowifi-save-card');
    if (saveBtn) saveBtn.textContent = '请先重新选择卡片';
    const delBtn = document.getElementById('btn-vowifi-delete-card');
    if (delBtn) delBtn.classList.add('hidden');
  }
  if (!box) return;
  const selectedId = selectedTarget ? selectedTarget.id : '';
  box.innerHTML = `
    <div class="text-[11px] text-slate-400">点击卡片切换当前编辑对象（支持停用卡与多号码运行期间直接修改）：</div>
    <div class="grid grid-cols-1 sm:grid-cols-2 gap-1.5">
      ${targets.map(t => {
        const active = t.id === selectedId;
        const wrapCls = active
          ? 'border-cyan-400/70 bg-cyan-500/10'
          : 'border-slate-700/80 bg-slate-900/90 hover:border-slate-500';
        const statusBadge = t.is_default
          ? '<span class="px-1.5 py-0.5 rounded bg-slate-800 text-slate-300 text-[10px]">公共默认</span>'
          : t.enabled
          ? '<span class="px-1.5 py-0.5 rounded bg-emerald-500/20 text-emerald-300 text-[10px]">在用</span>'
          : t.available
          ? '<span class="px-1.5 py-0.5 rounded bg-slate-800 text-slate-400 text-[10px]">已停用</span>'
          : '<span class="px-1.5 py-0.5 rounded bg-amber-500/20 text-amber-300 text-[10px]">离线记录</span>';
        const pol = t.policy;
        const pdnTag = (pol && pol.pdn_type && pol.pdn_type !== 'auto') ? `/${pol.pdn_type}` : '';
        const autoTag = pol && pol.auto_start_on_switch ? ' · 自启' : '';
        const metaLine = t.is_default
          ? `${escapeHtml((vowifiLastConfigObj && vowifiLastConfigObj.preset) || '')}/${escapeHtml((vowifiLastConfigObj && vowifiLastConfigObj.route_mode) || '')}`
          : pol
          ? `${escapeHtml(pol.preset || '')}/${escapeHtml(pol.route_mode || '')}${escapeHtml(pdnTag)}${autoTag}`
          : '沿用默认模板';
        const subMeta = [t.phone, t.iccid_masked ? `ICCID …${t.iccid_masked.slice(-4)}` : ''].filter(Boolean).join(' · ');
        return `
          <div class="flex items-stretch justify-between gap-1 rounded-xl border px-2.5 py-2 text-[11px] font-mono text-slate-200 transition ${wrapCls}">
            <button type="button" data-action="selectVowifiCardTarget" ${dataArgs(t.id)} class="flex-1 min-w-0 text-left space-y-0.5">
              <div class="flex items-center gap-1.5 flex-wrap">
                <strong class="truncate">${escapeHtml(t.label)}</strong>
                ${statusBadge}
              </div>
              <div class="text-[10px] text-slate-400 truncate">${escapeHtml(subMeta ? `${subMeta} · ` : '')}${metaLine}</div>
            </button>
            ${(!t.is_default && t.policy_key) ? `<button type="button" data-action="deleteVowifiPolicy" ${dataArgs(t.policy_key)} class="px-1.5 text-rose-400 hover:text-rose-300 self-start" title="移除此卡专属策略">×</button>` : ''}
          </div>
        `;
      }).join('')}
    </div>
  `;
}

function onVowifiPresetChange() {
  markVowifiCardDirty();
  const sel = document.getElementById('vowifi-preset-select');
  if (!sel) return;
  const pid = sel.value;
  const p = vowifiPresetsCache.find(x => x.id === pid);
  const notesEl = document.getElementById('vowifi-preset-notes');
  if (notesEl) notesEl.textContent = (p && p.notes) ? p.notes : '';
  if (p && pid !== 'custom') {
    const setVal = (id, v) => { const el = document.getElementById(id); if (el) el.value = v ?? ''; };
    setVal('vowifi-smsc', '');
    setVal('vowifi-epdg-host', p.epdg_host || '');
    setVal('vowifi-ims-domain', p.ims_domain || '');
    setVal('vowifi-apn', p.apn || 'ims');
    setVal('vowifi-dh-group', String(p.dh_group || 14));
    setVal('vowifi-epdg-port', p.epdg_port || 500);
    setVal('vowifi-ip-family', p.ip_family || 'ipv4');
    setVal('vowifi-pdn-type', vowifiPdnType(p.pdn_type));
    setVal('vowifi-ipsec-3gpp', p.ipsec_3gpp || 'auto');
    setVal('vowifi-sip-transport', p.sip_transport || 'udp');
  }
}

function onVowifiRouteModeChange() {
  const rm = (document.getElementById('vowifi-route-mode') || {}).value || 'auto';
  const box = document.getElementById('vowifi-socks5-box');
  if (box) box.classList.toggle('hidden', rm !== 'socks5' && rm !== 'auto');
}

function onVowifiTargetLangChange() {
  const sel = document.getElementById('vowifi-gemini-target-lang');
  const cust = document.getElementById('vowifi-gemini-custom-lang');
  if (sel && cust) {
    cust.classList.toggle('hidden', sel.value !== 'custom');
  }
}

function collectVowifiCardPayload() {
  const val = (id, d = '') => { const el = document.getElementById(id); return el ? el.value : d; };
  const chk = (id, d = false) => { const el = document.getElementById(id); return el ? Boolean(el.checked) : d; };
  return {
    preset: val('vowifi-preset-select', 'vodafone_nl'),
    route_mode: val('vowifi-route-mode', 'auto'),
    socks5_host: val('vowifi-socks5-host', '').trim(),
    socks5_port: parseInt(val('vowifi-socks5-port', '1080'), 10) || 1080,
    socks5_user: val('vowifi-socks5-user', '').trim(),
    dh_group: parseInt(val('vowifi-dh-group', '14'), 10) || 14,
    epdg_host: val('vowifi-epdg-host', '').trim(),
    ims_domain: val('vowifi-ims-domain', '').trim(),
    apn: val('vowifi-apn', 'ims').trim(),
    epdg_port: parseInt(val('vowifi-epdg-port', '500'), 10) || 500,
    ip_family: val('vowifi-ip-family', 'ipv4'),
    pdn_type: val('vowifi-pdn-type', 'auto'),
    ipsec_3gpp: val('vowifi-ipsec-3gpp', 'auto'),
    sip_transport: val('vowifi-sip-transport', 'udp'),
    nat_keepalive: parseInt(val('vowifi-nat-keepalive', '25'), 10) || 25,
    dpd_interval: parseInt(val('vowifi-dpd-interval', '120'), 10) || 120,
    reg_expires: parseInt(val('vowifi-reg-expires', '3600'), 10) || 3600,
    smsc: val('vowifi-smsc', '').trim(),
    force_natt: chk('vowifi-force-natt', true),
    auto_start_on_switch: chk('vowifi-auto-start-on-switch', false),
  };
}

function collectVowifiGlobalPayload() {
  const val = (id, d = '') => { const el = document.getElementById(id); return el ? el.value : d; };
  const chk = (id, d = false) => { const el = document.getElementById(id); return el ? Boolean(el.checked) : d; };
  const callMode = val('vowifi-call-mode', 'reject') || 'reject';
  const selLang = val('vowifi-gemini-target-lang', '简体中文');
  const custLang = val('vowifi-gemini-custom-lang', '').trim();
  const targetLang = selLang === 'custom' ? (custLang || '简体中文') : selLang;
  const silRaw = parseInt(val('vowifi-voice-silence-hangup', '5'), 10);
  const payload = {
    clear_socks5_pass: chk('vowifi-clear-socks5-pass', false),
    slot: parseInt(val('vowifi-slot', '2'), 10) || 2,
    reject_code: parseInt(val('vowifi-reject-code', '486'), 10) || 486,
    subscribe_reg: chk('vowifi-subscribe-reg', true),
    push_sms: chk('vowifi-push-sms', true),
    push_calls: chk('vowifi-push-calls', true),
    call_mode: callMode,
    reject_calls: callMode === 'reject',
    voice_max_duration: parseInt(val('vowifi-voice-max-duration', '35'), 10) || 35,
    voice_silence_hangup: Number.isNaN(silRaw) ? 5 : silRaw,
    voice_auto_dtmf: val('vowifi-voice-auto-dtmf', '').trim(),
    voice_auto_dtmf_delay: parseInt(val('vowifi-voice-auto-dtmf-delay', '3'), 10) || 3,
    voice_whitelist: val('vowifi-voice-whitelist', '').trim(),
    voice_auto_disarm: chk('vowifi-voice-auto-disarm', true),
    gemini_enabled: chk('vowifi-gemini-enabled', false),
    clear_gemini_api_key: chk('vowifi-gemini-clear-key', false),
    gemini_model: val('vowifi-gemini-model', 'gemini-2.5-flash').trim() || 'gemini-2.5-flash',
    gemini_api_base: val('vowifi-gemini-api-base', 'https://generativelanguage.googleapis.com').trim(),
    gemini_target_lang: targetLang,
    autostart: chk('vowifi-autostart-chk', false),
  };
  const pwd = val('vowifi-socks5-pass', '');
  if (pwd) payload.socks5_pass = pwd;
  const gkey = val('vowifi-gemini-api-key', '').trim();
  if (gkey) payload.gemini_api_key = gkey;
  const multi = document.getElementById('vowifi-multi-enabled');
  if (multi && !multi.disabled) {
    payload.multi_enabled = multi.checked === true;
    if (payload.multi_enabled) payload.multi_profiles = [...vowifiChosen];
    payload.busy_call_mode = payload.multi_enabled && val('vowifi-busy-call-mode') === 'record' ? 'record' : 'reject';
  }
  return payload;
}

function collectVowifiFormPayload() {
  return { ...collectVowifiGlobalPayload(), ...collectVowifiCardPayload() };
}

// All actions that persist the full form (including start and probe) must go
// through the same consent gate. A status poll never enables either option.
function confirmedVowifiConfig() {
  if (!vowifiConfigLoaded) {
    showToast('请先刷新并读取通信配置', false);
    return null;
  }
  const form = collectVowifiGlobalPayload();
  if (sim2Standby.protected && (form.multi_enabled ?? vowifiLastConfigObj.multi_enabled)) {
    showToast('双待期间仅支持单号，请取消多号码待机后保存', false);
    return null;
  }
  if (!form.multi_enabled) return form;
  if (form.slot !== 2 || form.multi_profiles.length < 2 || form.multi_profiles.length > 8) {
    showToast('多号码待机需选择 SIM 2 上的 2 至 8 个号码', false);
    return null;
  }
  const cfg = vowifiLastConfigObj;
  const changed = !cfg.multi_enabled || JSON.stringify(form.multi_profiles) !== JSON.stringify(cfg.multi_profiles);
  if (changed) {
    const current = vowifiCandidates.filter(c => c.available && c.enabled);
    if (current.length !== 1 || !vowifiChosen.has(current[0].line_id) ||
        form.multi_profiles.some(id => !vowifiCandidates.some(c => c.available && c.line_id === id))) {
      showToast('请重新读取 SIM 2，选择可用号码并包含卡上当前启用的号码', false);
      return null;
    }
    if (!confirm(`启用 ${form.multi_profiles.length} 个号码待机？\n服务运行时会按需切换 SIM 2 的 eSIM 配置，可能导致副卡短暂刷新或原号码离线。运营商可能不允许同时待机。eSIM 通知不会自动发送。`)) return null;
  }
  if (form.busy_call_mode === 'record' &&
      (changed || cfg.busy_call_mode !== 'record' || form.voice_whitelist !== (cfg.voice_whitelist || '')) &&
      !confirm('确认开启忙时自动接听并本地录音？\n仅在正常通话接通时生效，白名单留空将接听其他号码的所有来电。请确认已告知来电人并取得所需同意。')) return null;
  return form;
}

async function saveCurrentVowifiPolicy() {
  if (!vowifiConfigLoaded) {
    showToast('请先刷新并读取通信配置', false);
    return;
  }
  const target = findVowifiCardTarget(vowifiSelectedCardTarget);
  if (!target) {
    showToast('当前所选卡片已失效，请重新选择卡片或读取 SIM 2 号码', false);
    return;
  }
  const reqEditGen = vowifiCardEditGen;
  if (target.is_default) {
    const cardPayload = collectVowifiCardPayload();
    return enqueueVowifiWrite(async () => {
      const res = await apiCall('vowifi.config_set', cardPayload);
      if (res && res.ok) {
        showToast(res.msg || '默认兜底模板已保存');
        renderVowifiStatus(res, false, true);
        if (vowifiSelectedCardTarget === '__default__' && (!vowifiCardFormDirty || vowifiCardEditGen === reqEditGen)) {
          const updated = findVowifiCardTarget('__default__');
          if (updated) fillVowifiCardForm(updated);
        }
        renderVowifiCardPolicies(vowifiPoliciesCache);
        syncVowifiSaveCardButtons();
        if (esimOverviewCache && esimOverviewCache.ok) renderEsimOverview(esimOverviewCache);
      } else {
        showToast((res && res.error) || '保存默认兜底模板失败', false);
      }
    });
  }
  if (!isVowifiCardTargetSaveable(target)) {
    showToast('所选卡片缺少唯一卡片标识，请先点击「读取 SIM 2 号码」后重试', false);
    return;
  }
  const reqTargetId = target.id;
  const req = {
    config: collectVowifiCardPayload(),
  };
  if (isVowifiLineID(target.line_id)) {
    req.line_id = target.line_id;
  } else {
    req.key = target.policy_key;
  }
  if (!target.policy?.label && target.label) req.label = target.label;
  return enqueueVowifiWrite(async () => {
    const res = await apiCall('vowifi.policy_save', req);
    if (res && res.ok) {
      showToast(res.msg || '已保存此卡专属策略');
      renderVowifiStatus(res, false, true);
      if (vowifiSelectedCardTarget === reqTargetId && (!vowifiCardFormDirty || vowifiCardEditGen === reqEditGen)) {
        const updated = findVowifiCardTarget(reqTargetId);
        if (updated) fillVowifiCardForm(updated);
      }
      renderVowifiCardPolicies(vowifiPoliciesCache);
      syncVowifiSaveCardButtons();
      if (esimOverviewCache && esimOverviewCache.ok) renderEsimOverview(esimOverviewCache);
    } else {
      showToast((res && res.error) || '保存专属策略失败', false);
    }
  });
}

async function deleteVowifiPolicy(key) {
  if (!confirm(`确定移除卡片策略 ${key} 吗？`)) return;
  const before = findVowifiCardTarget(vowifiSelectedCardTarget);
  const deletedTarget = findVowifiCardTarget(key);
  const deletedTargetId = (before && !before.is_default && before.policy_key === key)
    ? before.id
    : (deletedTarget && !deletedTarget.is_default ? deletedTarget.id : '');
  const reqEditGen = vowifiCardEditGen;
  return enqueueVowifiWrite(async () => {
    const res = await apiCall('vowifi.policy_delete', { key });
    if (res && res.ok) {
      showToast(res.msg || '已删除卡片策略');
      renderVowifiStatus(res, false, true);
      const currentTarget = findVowifiCardTarget(vowifiSelectedCardTarget);
      const matchesDeleted = Boolean(
        deletedTargetId
          ? vowifiSelectedCardTarget === deletedTargetId
          : (currentTarget && !currentTarget.is_default && !currentTarget.line_id && !isVowifiMaskAmbiguous(key)
            && (currentTarget.policy_key === key || currentTarget.iccid_masked === key) && !currentTarget.policy)
      );
      if (matchesDeleted && currentTarget && (!vowifiCardFormDirty || vowifiCardEditGen === reqEditGen)) {
        fillVowifiCardForm(currentTarget);
      }
      renderVowifiCardPolicies(vowifiPoliciesCache);
      syncVowifiSaveCardButtons();
      if (esimOverviewCache && esimOverviewCache.ok) renderEsimOverview(esimOverviewCache);
    } else {
      showToast((res && res.error) || '移除策略失败', false);
    }
  });
}

async function saveVowifiConfig() {
  const payload = confirmedVowifiConfig();
  if (!payload) return;
  const reqGlobalGen = vowifiGlobalEditGen;
  const reqGlobalSnap = JSON.stringify(payload);
  return enqueueVowifiWrite(async () => {
    showToast('正在保存 VoWiFi 配置...');
    const res = await apiCall('vowifi.config_set', payload);
    if (res && res.ok) {
      showToast(payload.multi_enabled || vowifiLines().length
        ? '已保存。请在通信空闲时手动停止并启动服务，新设置才会生效。'
        : res.msg || 'VoWiFi 配置已保存');
      const globalUnchanged = vowifiGlobalEditGen === reqGlobalGen && JSON.stringify(collectVowifiGlobalPayload()) === reqGlobalSnap;
      renderVowifiStatus(res, globalUnchanged, !globalUnchanged);
    } else {
      showToast('保存失败: ' + ((res && res.error) || ''), false);
    }
  });
}

async function controlVowifiService(action, lineID = '') {
  const starting = action === 'start' || action === 'restart';
  if (starting && standbyStartBlock()) return showToast(standbyStartBlock(), false);
  const payload = action === 'start' ? confirmedVowifiConfig() : null;
  if (action === 'start' && !payload) return;
  const request = lineID ? { line_id: lineID } : {};
  if (sim2Standby.active && starting) {
    if (normalizeEsimSlot(payload?.slot ?? vowifiLastConfigObj.slot) !== 2) {
      return showToast('双待期间仅支持用 SIM 2 启动 Wi-Fi 通话，请先核对通信卡槽', false);
    }
    if (lineID || (payload?.multi_enabled ?? vowifiLastConfigObj.multi_enabled)) {
      return showToast('双待期间仅支持单号，请先关闭多号码待机', false);
    }
    if (!confirm('已确认当前号码完成运营商激活，允许启动单号 Wi-Fi 通话？本次授权仅在本轮开机内有效。')) return;
    request.confirm_standby_activation = true;
  }
  if (lineID && !vowifiLines().some(l => l.line_id === lineID)) return showToast('号码已变化，请刷新', false);
  if (action === 'reregister' && vowifiLines().some(l => l.active_call)) {
    return showToast('通话或录音中，请稍后再重新注册', false);
  }
  return withBusy(null, async () => {
    const actMap = { start: '启动隧道', stop: '停止隧道', restart: '重启隧道', reregister: '重连注册' };
    showToast(`正在${actMap[action] || action}...`);
    if (action === 'start') {
      const saved = await apiCall('vowifi.config_set', payload);
      if (!saved?.ok) return showToast('配置未保存，未启动 VoWiFi。' + (saved?.error || ''), false);
    }
    const res = await apiCall(`vowifi.${action}`, request);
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
  const line = selectedVowifiLine('call');
  if (!line) return;
  return withBusy(null, async () => {
    showToast('正在执行 USSI 交互...');
    const res = await apiCall('vowifi.ussd', { action, code, ...line }, { timeout: 65000 });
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
  const line = selectedVowifiLine('call', false);
  if (!line) return;
  showToast('正在检查 GSMA TS.43 / WFC 开通资格...');
  const res = await apiCall('vowifi.entitlement', line);
  if (res && res.ok) {
    renderVowifiEntitlementResult(res);
    showToast(res.entitled ? 'WFC 资格检查通过' : '已获取 WFC 资格检查结果');
    loadVowifiStatus(false, true);
  } else {
    const outEl = document.getElementById('vowifi-ts43-output');
    if (outEl) {
      outEl.classList.remove('hidden');
      outEl.innerHTML = `<div class="text-amber-300 break-anywhere">${escapeHtml((res && res.error) || 'TS.43 检查失败')}</div>`;
    }
    showToast((res && res.error) || 'TS.43 检查失败', false);
  }
}

let vowifiAudio = null;
function audioStatus(text) {
  const el = document.getElementById('vowifi-audio-status');
  if (el) el.textContent = text;
}

function syncVowifiAudio(st) {
  const ac = st.active_call;
  const ready = ['active', 'confirmed'].includes(ac?.state) && !st.voice_call_active && st.capabilities?.includes('browser_audio');
  if (vowifiAudio && (!ready || vowifiAudio.call_id !== ac.call_id)) stopVowifiAudio();
  const btn = document.getElementById('vowifi-audio-toggle');
  if (!btn) return;
  btn.disabled = !ready;
  btn.textContent = vowifiAudio ? '断开网页语音' : '连接麦克风和扬声器';
  if (!ready) audioStatus(st.voice_call_active ? '自动录音中' : '手动接通后可启用网页语音');
}

function stopVowifiAudio() {
  const link = vowifiAudio;
  if (!link) return;
  vowifiAudio = null;
  clearTimeout(link.timer);
  link.mic?.getTracks().forEach(t => t.stop());
  link.node?.disconnect();
  link.ctx.close().catch(() => {});
  if (link.opened) apiCall('vowifi.audio', { ...link.ids, action: 'close' }, { timeout: 2000, skipAuthHandling: true });
  audioStatus('网页语音已断开');
  syncVowifiAudio(vowifiLastStatusObj);
}

function audioBytes(link) {
  const frames = link.frames.splice(0, 8);
  let bytes = '';
  for (const frame of frames) bytes += String.fromCharCode(...new Uint8Array(frame));
  return btoa(bytes);
}

function playVowifiAudio(link, pcm) {
  const raw = atob(pcm);
  if (raw.length < 2 || raw.length % 2) return;
  const bytes = Uint8Array.from(raw, ch => ch.charCodeAt(0));
  const view = new DataView(bytes.buffer);
  const buf = link.ctx.createBuffer(1, bytes.length / 2, link.rate);
  const out = buf.getChannelData(0);
  for (let i = 0; i < out.length; i++) out[i] = view.getInt16(2 * i, true) / 32768;
  const now = link.ctx.currentTime;
  if (link.next > now + 0.25) return;
  const source = link.ctx.createBufferSource();
  source.buffer = buf;
  source.connect(link.ctx.destination);
  link.next = Math.max(now + 0.02, link.next);
  source.start(link.next);
  link.next += buf.duration;
}

const VOWIFI_AUDIO_MAX_RETRIES = 3;

function _isVowifiAudioTransientError(res) {
  if (!res) return true;
  const status = Number(res.status || 0);
  if (status === 401 || status === 403) return false;
  if (status >= 500 || status === 408 || status === 429) return true;
  const msg = String(res.error || res.message || res.name || '');
  if (!msg) return false;
  return /超时|timeout|abort|failed to fetch|network|load failed|econn|reset/i.test(msg);
}

async function exchangeVowifiAudio(link) {
  if (link !== vowifiAudio) return;
  const start = performance.now();
  let pcmOut = '';
  try {
    pcmOut = audioBytes(link);
  } catch (_) {
    stopVowifiAudio();
    showToast('网页语音采集异常，已断开', false);
    return;
  }
  let r = null;
  let thrownErr = null;
  try {
    r = await apiCall('vowifi.audio', { ...link.ids, action: 'exchange', pcm: pcmOut }, { timeout: 1800 });
  } catch (err) {
    thrownErr = err;
  }
  if (link !== vowifiAudio) return;

  if (!thrownErr && r?.ok && Number(r.rate) === link.rate) {
    link.failures = 0;
    if (r.pcm) {
      try {
        playVowifiAudio(link, r.pcm);
        link.playFailures = 0;
      } catch (_) {
        link.playFailures = (link.playFailures || 0) + 1;
        if (link.playFailures >= 2) {
          stopVowifiAudio();
          showToast('网页语音播放异常，已断开', false);
          return;
        }
      }
    }
    const quality = [r.codec, Number.isFinite(r.jitter_ms) ? '抖动 ' + r.jitter_ms + ' ms' : '',
      Number.isSafeInteger(r.rx_gaps) ? '音频序号缺口 ' + r.rx_gaps : ''].filter(Boolean);
    audioStatus(['麦克风已开启', '收包 ' + Number(r.rx_packets || 0), '发包 ' + Number(r.tx_packets || 0), ...quality].join(' · '));
    link.timer = setTimeout(() => exchangeVowifiAudio(link), Math.max(0, 80 - (performance.now() - start)));
    return;
  }

  const activeCall = vowifiLastStatusObj?.active_call;
  const callEnded = !activeCall || activeCall.call_id !== link.call_id ||
    (activeCall.state && !['active', 'confirmed'].includes(activeCall.state));
  const rateMismatch = !thrownErr && r?.ok && Number(r.rate) !== link.rate;
  const errObj = thrownErr || r;
  const status = Number(errObj?.status || 0);
  const isAuthExpired = status === 401;
  const isAuthDenied = status === 403;
  const transient = !isAuthExpired && !isAuthDenied && !rateMismatch && !callEnded && _isVowifiAudioTransientError(errObj);

  if (!isAuthExpired && !isAuthDenied && !callEnded && !rateMismatch && transient) {
    link.failures = (link.failures || 0) + 1;
    if (link.failures <= VOWIFI_AUDIO_MAX_RETRIES) {
      audioStatus(`网络抖动，正在重试 (${link.failures}/${VOWIFI_AUDIO_MAX_RETRIES})...`);
      link.timer = setTimeout(() => exchangeVowifiAudio(link), 120 * link.failures);
      return;
    }
  }

  stopVowifiAudio();
  if (isAuthExpired) return;
  const errMsg = r?.error || thrownErr?.error || thrownErr?.message || '';
  if (rateMismatch) {
    showToast('通话音频格式已变化，网页语音已断开', false);
  } else if (isAuthDenied) {
    showToast('网页语音已断开: ' + (errMsg || '权限不足 (403)'), false);
  } else if (!callEnded && (link.failures || 0) > VOWIFI_AUDIO_MAX_RETRIES) {
    showToast('网页语音连接因网络连续超时已断开', false);
  } else if (!callEnded && errMsg) {
    showToast('网页语音已断开: ' + errMsg, false);
  }
}

async function toggleVowifiAudio() {
  if (vowifiAudio) return stopVowifiAudio();
  const ac = vowifiLastStatusObj.active_call;
  if (!ac?.call_id || !['active', 'confirmed'].includes(ac.state) || vowifiLastStatusObj.voice_call_active) return;
  if (!window.isSecureContext || !navigator.mediaDevices?.getUserMedia || !window.AudioWorkletNode) {
    return showToast('麦克风需要受信任的 HTTPS 或本机访问，并使用支持 AudioWorklet 的浏览器', false);
  }
  const id = Array.from(crypto.getRandomValues(new Uint8Array(16)), x => x.toString(16).padStart(2, '0')).join('');
  const ids = { call_id: ac.call_id, stream_id: id };
  const link = { ids, call_id: ac.call_id, ctx: new AudioContext({ latencyHint: 'interactive' }), frames: [], next: 0, failures: 0, playFailures: 0 };
  vowifiAudio = link;
  syncVowifiAudio(vowifiLastStatusObj);
  audioStatus('等待麦克风授权');
  try {
    await link.ctx.resume();
    if (link !== vowifiAudio) return;
    const mic = await navigator.mediaDevices.getUserMedia({ audio: { echoCancellation: true, noiseSuppression: true, channelCount: 1 } });
    if (link !== vowifiAudio) { mic.getTracks().forEach(t => t.stop()); return; }
    link.mic = mic;
    mic.getAudioTracks()[0].onended = () => { if (link === vowifiAudio) stopVowifiAudio(); };
    await link.ctx.audioWorklet.addModule('/modules/voice_pcm.js?v=' + MODULE_VERSIONS['voice_pcm.js']);
    if (link !== vowifiAudio) return;
    const r = await apiCall('vowifi.audio', { ...ids, action: 'open' }, { timeout: 2000 });
    if (link !== vowifiAudio) {
      if (r?.ok) apiCall('vowifi.audio', { ...ids, action: 'close' });
      return;
    }
    link.opened = Boolean(r?.ok);
    if (!link.opened || ![8000, 16000].includes(r.rate)) throw new Error();
    link.rate = r.rate;
    link.node = new AudioWorkletNode(link.ctx, 'voice-pcm', { processorOptions: { rate: r.rate } });
    link.node.port.onmessage = e => {
      if (link !== vowifiAudio) return;
      link.frames.push(e.data);
      if (link.frames.length > 8) link.frames.shift();
    };
    link.ctx.createMediaStreamSource(mic).connect(link.node);
    // The processor emits silence locally so microphone samples never loop back.
    link.node.connect(link.ctx.destination);
    exchangeVowifiAudio(link);
  } catch (_) {
    if (link === vowifiAudio) {
      stopVowifiAudio();
      showToast('语音连接失败，请检查麦克风权限、通话状态或其他页面占用', false);
    }
  }
}

window.addEventListener('pagehide', stopVowifiAudio);

async function endVowifiRecording(lineID, callID) {
  const line = vowifiLines().find(l => l.line_id === lineID);
  if (!line?.voice_call_active || !callID || line.active_call?.call_id !== callID) {
    return showToast('录音状态已变化，请刷新', false);
  }
  return withBusy(null, async () => {
    const res = await apiCall('vowifi.call', { action: 'hangup', call_id: callID, line_id: lineID });
    showToast(res?.ok ? '已请求结束此路录音' : res?.error || '请刷新核对录音状态', !!res?.ok);
    if (vowifiStatusRequest) await vowifiStatusRequest;
    await loadVowifiStatus(false, true);
  }, '', 'vowifi.recording.' + callID);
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
  const callID = action === 'dial' ? '' : vowifiLastStatusObj.active_call?.call_id;
  if (action !== 'dial' && !callID) return showToast('通话已结束，请刷新状态', false);
  const line = action === 'dial' ? selectedVowifiLine('call') : {};
  if (!line) return;
  return withBusy(null, async () => {
    const res = await apiCall('vowifi.call', { action, call_id: callID, to: to.trim(), digits: digits.trim(), ...line });
    if (res?.ok && action === 'hangup') stopVowifiAudio();
    showToast(res?.msg || res?.error || '通话指令失败', Boolean(res?.ok));
    if (vowifiStatusRequest) await vowifiStatusRequest;
    await loadVowifiStatus(false, true);
  }, '', 'vowifi.call.' + action);
}

async function armVowifiVoiceOtp(seconds = 300) {
  const line = selectedVowifiLine('call');
  if (!line) return;
  return withBusy(null, async () => {
    const res = await apiCall('vowifi.voice_arm', { seconds: Number(seconds) || 300, ...line });
    if (res && res.ok) {
      showToast(res.msg || '已开启临时语音接听窗口');
      renderVowifiStatus(res, false, true);
    } else {
      showToast((res && res.error) || '开启语音接听窗口失败', false);
    }
  }, '开启中...', 'vowifi.voice_arm');
}

async function disarmVowifiVoiceOtp() {
  const res = await apiCall('vowifi.voice_disarm', {});
  if (res && res.ok) {
    showToast(res.msg || '已关闭语音接听窗口');
    renderVowifiStatus(res, false, true);
  } else {
    showToast((res && res.error) || '关闭语音窗口失败', false);
    await loadVowifiStatus(false, true);
  }
}

async function testVowifiGemini() {
  const hint = document.getElementById('vowifi-gemini-test-hint');
  if (hint) {
    hint.className = 'text-[11px] text-cyan-300';
    hint.textContent = '正在测试 Gemini API...';
  }
  const form = collectVowifiGlobalPayload();
  const res = await apiCall('vowifi.gemini_test', {
    gemini_api_key: form.gemini_api_key || '',
    clear_gemini_api_key: form.clear_gemini_api_key,
    gemini_model: form.gemini_model,
    gemini_api_base: form.gemini_api_base,
  });
  if (hint) {
    hint.className = res && res.ok ? 'text-[11px] text-emerald-300' : 'text-[11px] text-rose-300';
    hint.textContent = (res && res.ok) ? (res.msg || 'Gemini API 连通正常') : ((res && res.error) || '测试失败');
  }
  showToast((res && res.ok) ? (res.msg || 'Gemini API 连通正常') : ((res && res.error) || 'Gemini 测试失败'), Boolean(res && res.ok));
}

async function retranscribeVowifiVoice(msgId) {
  if (!msgId) return;
  showToast('正在使用当前目标语言重新调用 Gemini 识别...');
  const res = await withBusy(null, () => apiCall('vowifi.voice_retranscribe', { id: msgId }, { timeout: 65000 }), '识别中...', 'voice.asr.' + msgId);
  if (!res) return;
  if (res && res.ok) {
    showToast(res.msg || '重新识别与翻译完成');
    loadVowifiMessages(false);
  } else {
    showToast((res && res.error) || '重新识别失败', false);
  }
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
    box.innerHTML = `<div class="text-rose-300 break-anywhere">探测失败: ${escapeHtml((res && res.error) || (res && res.reason) || '未知错误')}</div>`;
    return;
  }
  const readyBadge = res.ready_for_vowifi
    ? '<span class="px-2 py-0.5 rounded bg-emerald-500/20 text-emerald-300 border border-emerald-500/30">就绪</span>'
    : '<span class="px-2 py-0.5 rounded bg-amber-500/20 text-amber-300 border border-amber-500/30">未就绪</span>';
  const identity = networkIdentityLabel(res.network_identity);
  const goWriteBtn = res.blank_seed
    ? `<button data-action="switchEsimSubtab" ${dataArgs('install')} class="mt-2 px-3 py-1 rounded-lg bg-purple-600/30 hover:bg-purple-600/40 text-purple-200 border border-purple-500/40 font-sans font-semibold transition">前往「写卡与回执」写入号码 →</button>`
    : '';
  box.innerHTML = `
    <div class="flex flex-wrap items-center justify-between gap-2 pb-1.5 border-b border-slate-800">
      <span class="text-white font-semibold min-w-0 break-anywhere">SIM ${normalizeEsimSlot(res.slot) || '--'} 探测结果 (当前上网主卡: SIM ${normalizeEsimSlot(res.active_data_slot) || '--'})</span>
      ${readyBadge}
    </div>
    <div class="text-slate-300 break-anywhere">ICCID: ${escapeHtml(res.iccid_masked || '--')} · IMSI: ${escapeHtml(res.imsi_masked || '--')} · PLMN: ${escapeHtml((res.mcc && res.mnc) ? `${res.mcc}-${res.mnc}` : '--')}</div>
    ${identity ? `<div class="text-cyan-300 break-anywhere">在用卡实读身份 · ${escapeHtml(identity)}。激活与注册状态需另行核实。</div>` : ''}
    <div class="text-slate-400 break-anywhere">USIM AID: ${escapeHtml(res.usim_aid || '--')} · ISIM AID: ${escapeHtml(res.isim_aid || '无 (按 USIM 推导)')}</div>
    ${res.epdg_fqdn ? `<div class="text-cyan-300 break-anywhere">推导 ePDG: ${escapeHtml(res.epdg_fqdn)} · IMS 域: ${escapeHtml(res.ims_domain || '--')}</div>` : ''}
    <div class="text-amber-200 font-sans pt-1 break-anywhere">${escapeHtml(res.reason || '')}</div>
    ${goWriteBtn}
  `;
}

async function runVowifiProbe() {
  return withBusy(null, async () => {
    const epdgHost = (document.getElementById('vowifi-epdg-host') || {}).value || '';
    const preset = (document.getElementById('vowifi-preset-select') || {}).value || 'vodafone_nl';
    if (preset === 'lebara_uk' && !epdgHost.trim()) {
      return showToast('Lebara UK 按卡识别网关。请先核实在用卡，未保存设置或启动探活', false);
    }
    const dhGroup = parseInt((document.getElementById('vowifi-dh-group') || {}).value || '14', 10) || 14;
    const port = parseInt((document.getElementById('vowifi-epdg-port') || {}).value || '500', 10) || 500;
    const ipFamily = (document.getElementById('vowifi-ip-family') || {}).value || 'ipv4';
    const box = document.getElementById('vowifi-probe-box');
    if (box) {
      box.classList.remove('hidden');
      box.innerHTML = '<div class="p-3 rounded-xl bg-slate-900/80 border border-purple-500/30 text-purple-200">📡 正在向 ePDG 发送 IKE_SA_INIT 探活矩阵（default / direct / socks5 × 500/4500）...</div>';
    }
    const socksHostEl = document.getElementById('vowifi-socks5-host');
    const socksHost = ((socksHostEl || {}).value || '').trim();
    const probePayload = {
      preset,
      host: epdgHost.trim(),
      ports: port === 4500 ? [4500] : [port, 4500],
      dh_group: dhGroup,
      ip_family: ipFamily,
      timeout: 2.5,
    };
    if (socksHostEl) {
      probePayload.socks5_host = socksHost;
      if (socksHost) {
        probePayload.socks5_port = parseInt((document.getElementById('vowifi-socks5-port') || {}).value || '1080', 10) || 1080;
        probePayload.socks5_user = ((document.getElementById('vowifi-socks5-user') || {}).value || '').trim();
      }
    }
    const res = await apiCall('vowifi.probe', probePayload, { timeout: 115000 });
    if (!res || !res.ok) {
      if (box) box.innerHTML = `<div class="p-3 rounded-xl bg-rose-950/50 border border-rose-500/30 text-rose-300 break-anywhere">探活启动失败: ${escapeHtml((res && res.error) || '')}</div>`;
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
    box.innerHTML = `<div class="p-3 rounded-xl bg-rose-950/50 border border-rose-500/30 text-rose-300 break-anywhere">探活异常: ${escapeHtml(probe.error)}</div>`;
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
        <td class="py-1.5 break-words text-slate-400">${escapeHtml(item.detail || '')}</td>
      </tr>
    `;
  }).join('');
  const sumCls = r.any_replied ? 'bg-emerald-950/40 border-emerald-500/30 text-emerald-200' : 'bg-amber-950/40 border-amber-500/30 text-amber-200';
  box.innerHTML = `
    <div class="p-3 rounded-xl border ${sumCls} text-[11px] leading-relaxed">${escapeHtml(r.summary || '')}</div>
    <div class="overflow-x-auto rounded-xl border border-slate-800 bg-slate-950/70 p-2.5">
      <table class="w-full text-left text-[11px] mobile-probe-table">
        <thead class="text-slate-400">
          <tr><th class="pb-1 pr-2">路由</th><th class="pb-1 pr-2">端口</th><th class="pb-1 pr-2">解析 IP</th><th class="pb-1 pr-2">状态</th><th class="pb-1 pr-2">RTT</th><th class="pb-1">细节</th></tr>
        </thead>
        <tbody>${rows}</tbody>
      </table>
    </div>
  `;
}

const pendingVowifiSms = new Map();

function _vowifiDeliveryConfirmed(m) {
  return m.delivery_status === 'ack' && m.delivery_confirmed === true &&
    Number.isInteger(m.parts) && m.parts > 0 && m.parts <= 255 && m.parts === m.delivered_parts;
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
  const key = JSON.stringify([to, text]);
  // Never turn a pending submit on one line into a second submit on another,
  // even if the user changes the selector or the original line goes offline.
  const prior = pendingVowifiSms.get(key);
  const query = Boolean(prior);
  const line = prior?.line || selectedVowifiLine('sms');
  if (!line) return;
  return withBusy(null, async () => {
    if (!query) {
      if (pendingVowifiSms.size >= 256) return showToast('待确认的短信过多，请先核实发送结果', false);
      const bytes = crypto.getRandomValues(new Uint8Array(16));
      pendingVowifiSms.set(key, { line, id: Array.from(bytes, n => n.toString(16).padStart(2, '0')).join('') });
    }
    const source = line.line_id ? ' #' + line.line_id.slice(0, 6) : '';
    showToast((query ? '正在查询原短信状态' : '正在通过 VoWiFi IMS 发送短信') + source);
    let res;
    try {
      // 独立查询方法避免旧版 Web 服务忽略 query_only 后重发短信。
      res = await apiCall(query ? 'vowifi.sms_status' : 'vowifi.send_sms',
        { to, text, operation_id: pendingVowifiSms.get(key).id, query_only: query, ...line },
        { timeout: query ? 10000 : 38000 });
    } catch (_) {
      res = null;
    }
    if (res && res.ok) {
      pendingVowifiSms.delete(key);
      showToast((_vowifiDeliveryConfirmed(res) ? '短信已送达' : (res.msg || '短信已提交')) + source);
      if (toEl.value.trim() === to && txtEl.value.trim() === text &&
          (document.getElementById('vowifi-sms-line')?.value || '') === (line.line_id || '')) txtEl.value = '';
    } else if (!res || res.pending || res.delivery_status === 'unknown' || res.status ||
               (query && res.delivery_status !== 'failed') ||
               /超时|timed? ?out|network|fetch|abort|load failed/i.test(res.error || '')) {
      showToast('短信结果待确认，再次点击只查询本次状态。请核对收件方，勿重复发送。', false);
    } else {
      pendingVowifiSms.delete(key);
      showToast('发送失败: ' + (res.error || '请检查 VoWiFi 注册状态'), false);
    }
    loadVowifiMessages();
  }, query ? '查询中...' : '发送中...', 'vowifi.send_sms');
}

function syncVowifiMobileInboxStage() {
  const pane = document.getElementById('vowifi-inbox-pane');
  const mainCol = document.getElementById('vowifi-inbox-main-col');
  if (!pane || !mainCol) return;
  if (vowifiInboxView !== 'threads') {
    pane.classList.add('hidden');
    pane.classList.remove('lg:block');
    mainCol.classList.remove('hidden', 'lg:flex');
    return;
  }
  const showDetail = vowifiMobileInboxStage === 'detail';
  pane.classList.toggle('hidden', showDetail);
  pane.classList.toggle('lg:block', showDetail);
  mainCol.classList.toggle('hidden', !showDetail);
  mainCol.classList.toggle('lg:flex', !showDetail);
}

function showVowifiThreadList() {
  vowifiMobileInboxStage = 'list';
  syncVowifiMobileInboxStage();
}

function openVowifiMobileCompose() {
  vowifiMobileInboxStage = 'detail';
  syncVowifiMobileInboxStage();
}

function setVowifiInboxView(mode) {
  vowifiInboxView = mode === 'timeline' ? 'timeline' : 'threads';
  if (vowifiInboxView === 'threads') vowifiMobileInboxStage = 'list';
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
  syncVowifiMobileInboxStage();
  if (bTh) bTh.className = vowifiInboxView === 'threads'
    ? 'px-2.5 py-1 rounded-lg bg-cyan-600/30 text-cyan-200 border border-cyan-500/40 text-[11px] font-semibold transition'
    : 'px-2.5 py-1 rounded-lg bg-slate-800 text-slate-300 border border-slate-700 text-[11px] transition';
  if (bTl) bTl.className = vowifiInboxView === 'timeline'
    ? 'px-2.5 py-1 rounded-lg bg-cyan-600/30 text-cyan-200 border border-cyan-500/40 text-[11px] font-semibold transition'
    : 'px-2.5 py-1 rounded-lg bg-slate-800 text-slate-300 border border-slate-700 text-[11px] transition';
  if (vowifiInboxData?.item_keys) return loadVowifiMessages(false, '');
  if (vowifiInboxData) renderVowifiInbox();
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
  if (_vowifiDeliveryConfirmed(m)) return '<span class="px-1.5 py-0.5 rounded text-[10px] bg-emerald-500/15 text-emerald-300 border border-emerald-500/30">已送达</span>';
  const segmented = Number.isInteger(m.parts) && m.parts > 1 && m.parts <= 255;
  const progress = n => segmented && Number.isInteger(n) && n > 0 && n <= m.parts ? ` ${n}/${m.parts}` : '';
  const delivered = progress(m.delivered_parts);
  const reports = delivered ? '<span class="text-[10px] text-slate-400">送达回执' + delivered + '</span>' : '';
  if (m.delivery_status === 'ack') return '<span class="px-1.5 py-0.5 rounded text-[10px] bg-emerald-500/15 text-emerald-300 border border-emerald-500/30">短信中心已确认</span>' + reports;
  if (m.delivery_status === 'failed') return `<span class="px-1.5 py-0.5 rounded text-[10px] bg-rose-500/15 text-rose-300 border border-rose-500/30" title="${escapeHtml(m.error || '')}">失败</span>`;
  if (m.delivery_status === 'accepted') {
    const acked = progress(m.acked_parts);
    return '<span class="px-1.5 py-0.5 rounded text-[10px] bg-cyan-500/15 text-cyan-300 border border-cyan-500/30">网关已受理</span>' +
      (acked ? '<span class="text-[10px] text-slate-400">中心确认' + acked + '</span>' : '') + reports;
  }
  return '<span class="px-1.5 py-0.5 rounded text-[10px] bg-amber-500/15 text-amber-300 border border-amber-500/30">状态待确认</span>';
}

let _vowifiInboxReqSeq = 0;
let vowifiInboxRenderKey = '';
let vowifiInboxScope = '';

async function loadVowifiMessages(forceCellular = false, before = null) {
  if (!isVowifiInboxVisible()) return;
  const reqSeq = ++_vowifiInboxReqSeq;
  const filters = _getVowifiInboxFilters();
  const scope = JSON.stringify([filters, vowifiInboxView]);
  const previous = scope === vowifiInboxScope ? vowifiInboxData : null;
  filters.view = vowifiInboxView;
  filters.page_size = 40;
  filters.thread_id = filters.view === 'threads' ? vowifiActiveThreadId : '';
  filters.before = before ?? previous?.before ?? '';
  if (previous?.item_keys && filters.before === (previous.before || '') &&
      filters.thread_id === (previous.thread_id || '')) {
    filters.revision = previous.revision;
    filters.known = previous.item_keys;
  }
  filters.force_cellular = !!forceCellular;
  filters.compact = true;
  const res = await apiCall('vowifi.inbox', filters);
  if (reqSeq !== _vowifiInboxReqSeq || !isVowifiInboxVisible() || scope !== JSON.stringify([_getVowifiInboxFilters(), vowifiInboxView])) return;
  if (!res || !res.ok) {
    if (res?.error && (forceCellular || !vowifiInboxData)) showToast(res.error, false);
    return { error: true };
  }
  if (res.unchanged) return res.cellular_ok === false ? { error: true } : undefined;
  if (Array.isArray(res.item_keys)) {
    const known = new Map((filters.known || []).map((key, i) => [key, previous.items[i]]));
    const changes = res.items;
    let index = 0;
    res.items = res.item_keys.map(key => known.get(key) || changes[index++]);
    if (res.items.some(item => !item) || index !== changes.length) {
      vowifiInboxScope = '';
      return { error: true };
    }
    if (res.thread_id) vowifiActiveThreadId = res.thread_id;
  }
  const key = res.revision || JSON.stringify([res.threads, res.items, res.cards, res.total_unread]);
  vowifiInboxScope = scope;
  if (key !== vowifiInboxRenderKey) {
    vowifiInboxRenderKey = key;
    vowifiInboxData = res;
    renderVowifiInbox();
  }
  if (res.cellular_ok === false) return { error: true };
}

function pageVowifiInbox(older) {
  return loadVowifiMessages(false, older ? vowifiInboxData?.next : '');
}

function vowifiPageButtons(res) {
  const button = (older, label) => `<button type="button" data-action="pageVowifiInbox" ${dataArgs(older)} class="px-2.5 py-1 rounded-lg bg-slate-800 text-cyan-300 text-xs">${label}</button>`;
  if (!res.before && !res.next) return '';
  return `<div class="flex items-center justify-center gap-2 py-2">${res.before ? button(false, '返回最新') : ''}${res.next ? button(true, '查看更早记录') : ''}</div>`;
}

function vowifiThreadMessages(thread, items) {
  return Array.isArray(thread.message_indexes)
    ? thread.message_indexes.filter(Number.isInteger).map(i => items[i]).filter(Boolean)
    : (thread.messages || []);
}

function inboxCount(value) {
  const count = typeof value === 'number' || typeof value === 'string' ? Number(value) : 0;
  return Number.isFinite(count) ? Math.max(0, Math.trunc(count)) : 0;
}

const vowifiInboxHtml = new WeakMap();

function setVowifiInboxHtml(el, html) {
  if (vowifiInboxHtml.get(el) === html) return;
  const active = document.activeElement;
  const messageId = active && el.contains(active) ? active.dataset.messageId : undefined;
  const scrollTop = el.scrollTop;
  const scrollLeft = el.scrollLeft;
  el.innerHTML = html;
  vowifiInboxHtml.set(el, html);
  if (messageId !== undefined) {
    const button = Array.from(el.querySelectorAll('[data-message-id]')).find(btn => (
      btn.dataset.messageId === messageId && btn.dataset.args === active.dataset.args
    ));
    if (button) button.focus({ preventScroll: true });
  }
  el.scrollTop = scrollTop;
  el.scrollLeft = scrollLeft;
}

function _voiceMetaHtml(m) {
  if (!m || m.kind !== 'call') return '';
  const parts = [];
  if (m.duration_sec || m.codec) {
    const dStr = m.duration_sec ? `${escapeHtml(m.duration_sec)}s` : '';
    const cStr = m.codec ? escapeHtml(m.codec) : '';
    parts.push(`<div class="text-[10px] font-mono text-slate-400">🎙️ ${[dStr, cStr].filter(Boolean).join(' · ')}</div>`);
  }
  if (m.translation) {
    const langTag = m.target_lang ? ` · ${escapeHtml(m.target_lang)}` : '';
    parts.push(`<div class="p-2 rounded-lg bg-cyan-950/45 border border-cyan-500/30 text-cyan-100 text-[11px] leading-relaxed"><span class="text-cyan-300 font-semibold">[译文${langTag}]</span> ${escapeHtml(m.translation)}</div>`);
  }
  if (m.transcript) {
    parts.push(`<div class="p-2 rounded-lg bg-slate-950/75 border border-slate-800 text-slate-300 text-[11px] leading-relaxed"><span class="text-slate-400">[原文]</span> ${escapeHtml(m.transcript)}</div>`);
  }
  if (m.audio_id) {
    const url = `/api/vowifi/recording?id=${encodeURIComponent(m.audio_id)}`;
    const localOnly = String(m.audio_id).startsWith('busy-voice-');
    parts.push(`
      <div class="flex flex-wrap items-center gap-2 pt-1">
        <audio controls preload="none" src="${url}" class="h-8 w-full flex-none sm:w-auto sm:flex-1 max-w-full min-w-0 sm:min-w-[200px]"></audio>
        ${localOnly ? '<span class="text-xs text-cyan-300">忙时录音 · 仅本地</span>' :
          `<button type="button" data-action="retranscribeVowifiVoice" data-stop-prop="1" data-message-id="${escapeHtml(m.id || '')}" ${dataArgs(m.id || '')} class="px-2 py-1 rounded-lg bg-indigo-600/25 hover:bg-indigo-600/40 text-indigo-200 border border-indigo-500/40 text-[10px] font-semibold transition">🔄 重新识别</button>`}
      </div>
    `);
  }
  return parts.join('');
}

function vowifiInboxLabel(row) {
  const name = row.card_label || row.label || '';
  const phone = row.card_phone || (row.iccid_masked ? '…' + row.iccid_masked.slice(-4) : '');
  const tag = isVowifiLineID(row.line_id) ? '#' + row.line_id.slice(0, 6) : '';
  const line = tag && !String(name).includes(tag) ? ' ' + tag : '';
  return escapeHtml(name + (phone ? ` (${phone})` : '') + line);
}

function vowifiInboxCards(res) {
  const cards = Array.isArray(res?.cards) ? res.cards.slice() : [];
  for (const line of vowifiLines()) {
    if (!cards.some(c => c.key === line.line_id)) {
      cards.push({ key: line.line_id, line_id: line.line_id, label: vowifiLineLabel(line), count: 0 });
    }
  }
  return cards;
}

function renderVowifiInboxCards(res) {
  const cardSel = document.getElementById('vowifi-inbox-card');
  if (!cardSel) return;
  const cards = vowifiInboxCards(res);
  const prev = cardSel.value;
  setVowifiInboxHtml(cardSel, '<option value="">全部卡片</option>' + cards.map(c => (
    `<option value="${escapeHtml(c.key)}">${vowifiInboxLabel(c)} · ${inboxCount(c.count)}</option>`
  )).join(''));
  cardSel.value = cards.some(c => c.key === prev) ? prev : '';
}

function renderVowifiInbox() {
  const res = vowifiInboxData || { threads: [], items: [], cards: [], total_unread: 0 };
  const threads = Array.isArray(res.threads) ? res.threads : [];
  const items = Array.isArray(res.items) ? res.items : [];
  const totalUnread = inboxCount(res.total_unread);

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

  renderVowifiInboxCards(res);

  if (threads.length && (!vowifiActiveThreadId || !threads.some(t => t.thread_id === vowifiActiveThreadId))) {
    vowifiActiveThreadId = threads[0].thread_id;
  }

  const thList = document.getElementById('vowifi-threads-list');
  if (thList && vowifiInboxView === 'threads') {
    const mobileBar = `<div class="lg:hidden flex items-center justify-between gap-2 pb-1"><span class="text-[11px] text-slate-400">共 ${threads.length} 个会话</span><button type="button" data-action="openVowifiMobileCompose" class="px-2.5 py-1 rounded-lg bg-cyan-600/20 text-cyan-200 border border-cyan-500/40 text-xs font-semibold">${threads.length ? '✍️ 查看对话 / 发短信' : '✍️ 发短信'}</button></div>`;
    if (!threads.length) {
      setVowifiInboxHtml(thList, mobileBar + '<div class="text-slate-500 text-center py-6">暂无会话记录</div>');
    } else {
      setVowifiInboxHtml(thList, mobileBar + threads.map(th => {
        const active = th.thread_id === vowifiActiveThreadId;
        const cls = active
          ? 'bg-cyan-950/50 border-cyan-500/50'
          : 'bg-slate-900/75 border-slate-800 hover:border-slate-700';
        const unread = inboxCount(th.unread_count);
        const unBadge = unread > 0
          ? `<span class="px-1.5 py-0.5 rounded-full text-[10px] font-mono bg-emerald-500 text-black font-bold">${unread}</span>`
          : '';
        const otpTag = th.last_otp
          ? `<span class="px-1.5 py-0.5 rounded text-[10px] font-mono bg-cyan-500/20 text-cyan-200 border border-cyan-500/40">${escapeHtml(th.last_otp)}</span>`
          : '';
        return `
          <button type="button" data-action="selectVowifiThread" ${dataArgs(th.thread_id)} class="w-full text-left block p-2.5 rounded-xl border ${cls} cursor-pointer space-y-1 transition">
            <div class="flex items-center justify-between gap-1.5 min-w-0">
              <span class="font-mono font-semibold text-white truncate min-w-0">${escapeHtml(th.peer || '未知')}</span>
              <div class="flex items-center gap-1 shrink-0">${otpTag}${unBadge}</div>
            </div>
            <div class="flex items-center justify-between gap-1.5 text-[10px] text-slate-400 min-w-0">
              <span class="truncate min-w-0">${vowifiInboxLabel(th)} · ${escapeHtml((th.channels || []).map(ch => ch === 'cellular' ? '蜂窝' : 'VoWiFi').join('/'))}</span>
              <span class="font-mono shrink-0">${escapeHtml((th.last_time || '').slice(5, 16))}</span>
            </div>
            <div class="text-[11px] text-slate-300 truncate">${escapeHtml(th.last_text || '')}</div>
          </button>
        `;
      }).join(''));
    }
  }

  const detailEl = document.getElementById('vowifi-thread-detail');
  if (detailEl && vowifiInboxView === 'threads') {
    const activeTh = threads.find(t => t.thread_id === vowifiActiveThreadId);
    if (!activeTh) {
      setVowifiInboxHtml(detailEl, `
        <div class="lg:hidden flex items-center justify-between gap-2 pb-2 border-b border-slate-800">
          <button type="button" data-action="showVowifiThreadList" class="px-2 py-1 rounded-lg bg-slate-800 text-cyan-300 border border-slate-700 text-xs shrink-0">← 返回会话</button>
          <span class="text-[11px] text-slate-400">新建短信</span>
        </div>
        <div class="text-slate-500 text-center py-10">暂无会话内容</div>
      `);
    } else {
      // Old panels supply nested messages. Compact replies reference the
      // timeline, in oldest-first order, for just the selected conversation.
      const messages = vowifiThreadMessages(activeTh, items);
      const bubbles = messages.map(m => {
        const isOut = m.direction === 'outbound';
        const alignCls = isOut ? 'ml-6 bg-cyan-950/45 border-cyan-700/50' : 'mr-6 bg-slate-900/90 border-slate-800';
        const chTag = m.channel === 'cellular'
          ? '<span class="px-1 py-0.5 rounded text-[9px] bg-indigo-500/20 text-indigo-300 border border-indigo-500/30">蜂窝</span>'
          : '<span class="px-1 py-0.5 rounded text-[9px] bg-emerald-500/15 text-emerald-300 border border-emerald-500/30">VoWiFi</span>';
        const otpBtn = m.otp_code
          ? `<button data-action="copyText" data-stop-prop="1" data-message-id="${escapeHtml(m.id || '')}" ${dataArgs(m.otp_code, '验证码')} class="px-2 py-0.5 rounded bg-cyan-500/25 hover:bg-cyan-500/35 text-cyan-200 border border-cyan-500/40 font-mono text-[10px]">复制 ${escapeHtml(m.otp_code)} 📋</button>`
          : '';
        return `
          <div class="p-2.5 rounded-xl border ${alignCls} space-y-1">
            <div class="flex flex-wrap items-center justify-between gap-1.5 text-[10px] text-slate-400">
              <div class="flex items-center gap-1.5">${chTag}<span>${isOut ? '发出' : (m.kind === 'call' ? '来电' : '收到')}</span>${_deliveryPillHtml(m)}${otpBtn}</div>
              <span class="font-mono text-slate-500">${escapeHtml(m.time || '')}</span>
            </div>
            <div class="text-slate-100 break-words leading-relaxed">${escapeHtml(m.text || '')}</div>
            ${_voiceMetaHtml(m)}
          </div>
        `;
      }).join('');
      setVowifiInboxHtml(detailEl, `
        <div class="flex flex-wrap items-center justify-between gap-2 pb-2 border-b border-slate-800">
          <div class="flex items-center gap-2 min-w-0">
            <button type="button" data-action="showVowifiThreadList" class="lg:hidden px-2 py-1 rounded-lg bg-slate-800 text-cyan-300 border border-slate-700 text-xs shrink-0">← 返回会话</button>
            <div class="font-mono font-bold text-white min-w-0 break-anywhere">${escapeHtml(activeTh.peer || '')}</div>
          </div>
          <span class="text-[10px] text-slate-400">${vowifiInboxLabel(activeTh)} (${inboxCount(activeTh.total_count)} 条)</span>
        </div>
        ${vowifiPageButtons(res)}
        <div class="space-y-2">${bubbles}</div>
      `);
    }
  }

  const listEl = document.getElementById('vowifi-messages-list');
  if (listEl && vowifiInboxView === 'timeline') {
    if (!items.length) {
      setVowifiInboxHtml(listEl, '<div class="text-slate-500 text-center py-4">暂无 VoWiFi 或蜂窝短信记录</div>');
    } else {
      setVowifiInboxHtml(listEl, items.map(m => {
        const isVoiceRecorded = m.kind === 'call' && (m.audio_id || m.voice_status === 'transcribed' || m.voice_status === 'recorded' || m.voice_status === 'transcribing' || m.voice_status === 'asr_failed');
        const dirLabel = m.kind === 'call' ? (isVoiceRecorded ? '🎙️ 语音录音' : '📞 来电拒接') : (m.direction === 'outbound' ? '📤 发出' : '📥 收到短信');
        const dirCls = m.kind === 'call' ? (isVoiceRecorded ? 'bg-indigo-500/20 text-indigo-200 border-indigo-500/35' : 'bg-amber-500/15 text-amber-300 border-amber-500/30') : (m.direction === 'outbound' ? 'bg-cyan-500/15 text-cyan-300 border-cyan-500/30' : 'bg-emerald-500/15 text-emerald-300 border-emerald-500/30');
        const chTag = m.channel === 'cellular'
          ? '<span class="px-1.5 py-0.5 rounded text-[10px] bg-indigo-500/20 text-indigo-300 border border-indigo-500/30">蜂窝</span>'
          : '<span class="px-1.5 py-0.5 rounded text-[10px] bg-slate-800 text-slate-300 border border-slate-700">VoWiFi</span>';
        const otpBtn = m.otp_code
          ? `<button data-action="copyText" data-stop-prop="1" data-message-id="${escapeHtml(m.id || '')}" ${dataArgs(m.otp_code, '验证码')} class="px-2 py-0.5 rounded bg-cyan-500/20 hover:bg-cyan-500/30 text-cyan-200 border border-cyan-500/40 font-mono">复制验证码 ${escapeHtml(m.otp_code)} 📋</button>`
          : '';
        return `
          <div class="p-3 rounded-xl bg-slate-900/75 border border-slate-800 space-y-1">
            <div class="flex flex-wrap items-center justify-between gap-2">
              <div class="flex flex-wrap items-center gap-1.5">
                <span class="px-1.5 py-0.5 rounded text-[10px] border ${dirCls}">${dirLabel}</span>
                ${chTag}
                <span class="px-1.5 py-0.5 rounded text-[10px] bg-slate-800 text-slate-300">${vowifiInboxLabel(m)}</span>
                <span class="font-mono font-semibold text-white">${escapeHtml(m.peer || '未知')}</span>
                ${_deliveryPillHtml(m)}
                ${otpBtn}
              </div>
              <span class="text-[10px] font-mono text-slate-500">${escapeHtml(m.time || '')}</span>
            </div>
            <div class="text-slate-200 break-words leading-relaxed">${escapeHtml(m.text || '')}</div>
            ${_voiceMetaHtml(m)}
          </div>
        `;
      }).join('') + vowifiPageButtons(res));
    }
  }
  syncVowifiMobileInboxStage();
}

async function selectVowifiThread(threadId) {
  if (vowifiInboxView !== 'threads' || vowifiInboxScope !== JSON.stringify([_getVowifiInboxFilters(), vowifiInboxView])) return;
  // A slow fetch for the previous click must not replace the conversation
  // when the user changes their mind and returns to the displayed page.
  if (vowifiInboxData?.thread_id === threadId && vowifiActiveThreadId !== threadId) ++_vowifiInboxReqSeq;
  if (vowifiInboxData?.item_keys && vowifiInboxData.thread_id !== threadId) {
    vowifiActiveThreadId = threadId;
    await loadVowifiMessages(false, '');
    if (vowifiActiveThreadId !== threadId || !isVowifiInboxVisible()) return;
    if (vowifiInboxData?.thread_id !== threadId) {
      vowifiActiveThreadId = vowifiInboxData?.thread_id || '';
      return;
    }
  }
  const th = vowifiInboxData?.threads?.find(t => t.thread_id === threadId);
  if (!th || vowifiInboxView !== 'threads') return;
  vowifiActiveThreadId = threadId;
  vowifiMobileInboxStage = 'detail';
  const toEl = document.getElementById('vowifi-sms-to');
  const sender = document.getElementById('vowifi-sms-line');
  if (sender) sender.value = vowifiLines().some(l => l.line_id === th.line_id && isImsRegistered(l)) ? th.line_id : '';
  if (toEl && /^\+?[0-9]{3,20}$/.test(String(th.peer || '').trim())) {
    toEl.value = th.peer.trim();
  } else if (toEl && usingVowifiLines()) {
    toEl.value = '';
  }
  renderVowifiInbox();
  if (th.unread_count > 0) {
    const unread = vowifiThreadMessages(th, vowifiInboxData.items || []).filter(m => m.unread && m.channel !== 'cellular');
    if (!unread.length) return;
    const req = unread.every(m => m.read_key)
      ? { read_keys: unread.map(m => m.read_key) }
      : { ids: unread.map(m => m.id).filter(Boolean) };
    const marked = await apiCall('vowifi.mark_read', req);
    if (!marked?.ok) return showToast(marked?.error || '标记已读失败', false);
    await loadVowifiMessages(false);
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
  if (!confirm('确定清空所有 VoWiFi 短信与来电记录？本操作无法撤销。下一步可选择是否删除关联录音。')) return;
  const delete_audio = confirm('是否同步删除这些记录关联的录音？确定将删除录音，取消则仅清空消息并保留录音缓存至自动过期。');
  const res = await apiCall('vowifi.messages_clear', { delete_audio });
  if (res && res.ok) {
    showToast(res.msg || '已清空记录');
    loadVowifiMessages();
  } else {
    showToast('清空失败: ' + ((res && res.error) || ''), false);
  }
}

let _esimDropzoneBound = false;
function initEsimQrDropzoneEvents() {
  if (_esimDropzoneBound) return;
  const dz = document.getElementById('esim-qr-dropzone');
  if (!dz) return;
  _esimDropzoneBound = true;
  dz.addEventListener('dragover', onEsimQrDragOver);
  dz.addEventListener('dragleave', onEsimQrDragLeave);
  dz.addEventListener('drop', onEsimQrDrop);
}
initEsimQrDropzoneEvents();
if (typeof document !== 'undefined' && typeof document.addEventListener === 'function') {
  document.addEventListener('keydown', ev => {
    if (ev.key === 'Escape' && esimOpModalState.open) closeEsimOpModal();
  });
}

window.registerActions({
  exportVowifiDiagnostics,
  getSelectedEsimSlot,
  jumpToEsimTab,
  onEsimSlotChange,
  closeEsimOpModal,
  getActiveEsimSubtab,
  onEsimDownloadOptions,
  copyEsimEid,
  ensureJsQrLoaded,
  decodeQrFromFile,
  onEsimQrFileSelect,
  onEsimQrDragOver,
  onEsimQrDragLeave,
  onEsimQrDrop,
  onEsimLpaInput,
  syncLpaFromParts,
  clearEsimForm,
  loadSimKeepalive,
  openKeepaliveModal,
  closeKeepaliveModal,
  setKeepaliveQuickDays,
  saveKeepaliveModal,
  promptSimKeepalive,
  saveEsimDefaultSmdp,
  touchSimKeepalive,
  resetStandbyEsimSlot,
  loadEsimOverview,
  renderEsimErrorState,
  renderEsimOverview,
  renderEsimDownloadBanner,
  resumeEsimDownload,
  startEsimDownloadPolling,
  submitEsimDownload,
  toggleEsimProfile,
  promptEsimNickname,
  promptEsimPhone,
  confirmDeleteEsimProfile,
  processEsimNotifications,
  removeEsimNotifications,
  switchEsimSubtab,
  refreshEsimWorkspace,
  copyHeroVowifiMsisdn,
  openCardInbox,
  openCardVowifiConfig,
  stopVowifiPolling,
  isVowifiVisible,
  isVowifiInboxVisible,
  syncVowifiPolling,
  loadVowifiStatus,
  renderVowifiStatus,
  readVowifiProfiles,
  endVowifiRecording,
  onVowifiMultiChange,
  selectVowifiCardTarget,
  renderVowifiCardPolicies,
  onVowifiPresetChange,
  onVowifiRouteModeChange,
  onVowifiTargetLangChange,
  collectVowifiCardPayload,
  collectVowifiGlobalPayload,
  collectVowifiFormPayload,
  armVowifiVoiceOtp,
  disarmVowifiVoiceOtp,
  testVowifiGemini,
  retranscribeVowifiVoice,
  saveCurrentVowifiPolicy,
  deleteSelectedVowifiPolicy,
  deleteVowifiPolicy,
  saveVowifiConfig,
  controlVowifiService,
  renderVowifiEntitlementResult,
  sendVowifiUssd,
  checkVowifiEntitlement,
  controlVowifiCall,
  toggleVowifiAudio,
  stopVowifiAudio,
  runVowifiSimCheck,
  runVowifiProbe,
  pollVowifiProbe,
  renderVowifiProbeState,
  sendVowifiSms,
  setVowifiInboxView,
  onVowifiInboxFilterChange,
  loadVowifiMessages,
  pageVowifiInbox,
  renderVowifiInbox,
  selectVowifiThread,
  showVowifiThreadList,
  openVowifiMobileCompose,
  markAllVowifiRead,
  exportVowifiMessages,
  clearVowifiMessages
});
