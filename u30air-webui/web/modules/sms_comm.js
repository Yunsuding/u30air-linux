// U30 Air WebUI — SMS, Multi-Channel Push Forwarding, USSD, Voice Keep-Alive & AT Console Module
// Lazy-loaded native ES module; zero inline event attributes; zero personal strings.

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
let inboxSmsSlot = null;

async function fetchSmsList() {
  const reqSeq = ++_smsReqSeq;
  inboxSmsSlot = null;
  const container = document.getElementById('sms-list-container');
  if (container) container.innerHTML = '<div class="text-center py-6 text-xs text-slate-500">正在读取短信...</div>';
  const sl = getSelectedSmsSlot();
  const req = sl ? { slot: sl } : {};
  const res = await apiCall('sms.list', req);
  if (reqSeq !== _smsReqSeq) return;
  const messages = (res && res.messages) || (res && res.data && res.data.messages) || [];
  const badge = document.getElementById('sms-count-badge');
  if (!res?.ok || res.busy) {
    if (badge) badge.innerText = '状态未知';
    if (container) container.textContent = res?.error || '当前卡槽暂不可用，请稍后刷新';
    return;
  }
  inboxSmsSlot = res.slot || sl;
  if (badge) badge.innerText = `${messages.length} 条 · SIM ${res && res.slot ? res.slot : (sl || '主卡')}`;
  if (!container) return;

  if (messages.length) {
    container.innerHTML = messages.map(m => {
      const textBody = m.text || m.body || '';
      const sender = m.sender || m.number || m.from || '未知号码';
      const dateStr = m.time || m.date || m.timestamp || '';
      const msgId = Array.isArray(m.index) && m.index.length ? m.index : (m.id ?? m.index);
      const otp = m.otp_code || ((textBody.match(/\b\d{4,8}\b/) || [])[0] || '');
      const codeHtml = otp
        ? `<button type="button" data-action="copyText" ${dataArgs(otp)} class="px-2 py-0.5 rounded-lg bg-cyan-500/20 text-cyan-200 border border-cyan-500/40 text-[10px] font-mono font-bold hover:bg-cyan-500/35 ml-2 transition">🔑 复制验证码: ${escapeHtml(otp)}</button>`
        : '';
      return `
        <div class="p-3 bg-slate-900/75 border border-slate-800 hover:border-slate-700 rounded-xl space-y-1.5 text-xs transition">
          <div class="flex flex-wrap justify-between items-center gap-1 text-slate-400">
            <span class="font-bold text-white font-mono flex items-center flex-wrap">${escapeHtml(sender)}${codeHtml}</span>
            <span class="text-[11px] font-mono text-slate-400">${escapeHtml(dateStr)}</span>
          </div>
          <div class="text-slate-200 leading-relaxed break-words">${escapeHtml(textBody)}</div>
          <div class="flex justify-end pt-1">
            <button type="button" data-action="deleteSms" ${dataArgs(msgId, m.slot || res.slot || sl)} class="text-[10px] text-rose-400 hover:text-rose-300">删除短信</button>
          </div>
        </div>
      `;
    }).join('');
  } else {
    container.innerHTML = '<div class="text-center py-8 text-xs text-slate-500">当前所选卡槽收件箱暂无短信</div>';
  }
}


let pendingSms = null;
async function sendSms() {
  const to = document.getElementById('sms-to').value.trim();
  const content = document.getElementById('sms-content').value.trim();
  if (!to || !content) return showToast('请输入收件人号码和短信内容', false);
  return withBusy(null, async () => {
    const sl = getSelectedSmsSlot();
    showToast(`正在通过 ${sl ? ('SIM ' + sl) : '当前主卡'} 发送短信...`);
    const req = { number: to, text: content };
    if (sl) req.slot = sl;
    const fingerprint = JSON.stringify(req);
    const retry = pendingSms?.fingerprint === fingerprint;
    if (!retry) {
      const bytes = crypto.getRandomValues(new Uint8Array(16));
      pendingSms = { fingerprint, id: Array.from(bytes, n => n.toString(16).padStart(2, '0')).join('') };
    }
    const res = await apiCall('sms.send', { ...req, operation_id: pendingSms.id, query_only: retry }, { timeout: 105000 });
    if (res?.ok) {
      pendingSms = null;
      showToast('短信已发送成功');
      if (document.getElementById('sms-content').value.trim() === content) document.getElementById('sms-content').value = '';
    } else if (res?.pending || !res || res.status || /超时|network|fetch|abort|load failed/i.test(res.error || '')) {
      showToast('发送结果待确认，再次点击只查询本次状态。' + (res?.error || ''), false);
    } else {
      pendingSms = null;
      showToast('发送失败: ' + (res.error || '请确认该卡已驻网或处于活动态'), false);
    }
  }, '⏳ 发送中...', 'sms.send');
}

async function deleteSms(id, slot) {
  const sl = slot || getSelectedSmsSlot();
  if (!confirm(`确定删除 SIM ${sl || '主卡'} 上此短信及所有分片？`)) return;
  return withBusy(null, async () => {
    const res = await apiCall('sms.delete', sl ? { id, slot: sl } : { id }, { timeout: 160000 });
    if (res?.ok) showToast('短信已删除');
    else showToast(res?.error || '删除结果未确认，请刷新核对', false);
    await fetchSmsList();
  }, '删除中...', 'sms.delete');
}

async function deleteAllSms() {
  const sl = inboxSmsSlot;
  if (!sl) return showToast('请先刷新并确认收件箱卡槽', false);
  if (!confirm(`确定清空 ${sl ? ('SIM ' + sl) : '当前主卡'} 收件箱中的全部短信吗？`)) return;
  const req = { id: 'all' };
  if (sl) req.slot = sl;
  const res = await apiCall('sms.delete', req, { timeout: 130000 });
  if (res && res.ok) {
    showToast('已清空该卡槽短信');
    fetchSmsList();
  } else {
    showToast('清空失败: ' + ((res && res.error) || ''), false);
  }
}

let commPushConfigCache = {};

async function openEsimForwarding() {
  await switchTab('esim');
  invokeAction('switchEsimSubtab', 'forward');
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
    const metrics = res.watcher || {};
    rqEl.innerText = `重试队列：待重试 ${rq.pending || 0} 条 · 最早 ${rq.oldest_age_s || 0}s · 上轮巡检 ${metrics.last_round_ms || 0}ms · 累计超时 ${metrics.timeouts || 0} 次${rq.last_error ? ` · 最近失败: ${rq.last_error}` : ''}`;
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
      const lastCfg = window.vowifiLastConfigObj || {};
      const prevSms = lastCfg.push_sms !== false;
      const prevCalls = lastCfg.push_calls !== false;
      if (wantSms !== prevSms || wantCalls !== prevCalls) {
        const vRes = await apiCall('vowifi.config_set', { push_sms: wantSms, push_calls: wantCalls });
        if (vRes && vRes.ok && typeof window.renderVowifiStatus === 'function') window.renderVowifiStatus(vRes, false, true);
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
    const res = await apiCall('ussd.send', req, { timeout: 100000 });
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
  const res = await apiCall('ussd.cancel', req, { timeout: 40000 });
  if (!res?.ok) {
    const detail = 'USSD 关闭未确认，请检查会话。' + (res?.error || '');
    const box = document.getElementById('ussd-output-box');
    if (box) box.innerText = detail;
    return showToast(detail, false);
  }
  const outBox = document.getElementById('ussd-output-box');
  if (outBox) outBox.innerText = '// USSD 交互会话已关闭';
  showToast('已结束 USSD 会话');
}

async function loadCallStatus() {
  const sl = getSelectedSmsSlot();
  const res = await apiCall('call.status', sl ? { slot: sl } : {});
  const box = document.getElementById('call-status-box');
  if (!box || sl !== getSelectedSmsSlot()) return;
  if (!res?.ok) {
    box.innerText = res?.error || '当前通话状态未知，请刷新';
    return;
  }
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
  const res = await apiCall('call.hangup', sl ? { slot: sl } : {}, { timeout: 50000 });
  if (res?.ok) showToast(res.msg || '已确认通话结束');
  else showToast(res?.error || '未确认通话已结束，请再次检查', false);
  await loadCallStatus();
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

window.registerActions({
  getSelectedSmsSlot,
  onSmsSlotChange,
  loadSmsTab,
  fetchSmsList,
  sendSms,
  deleteSms,
  deleteAllSms,
  openEsimForwarding,
  syncSmsPushSummary,
  loadCommPushConfig,
  saveCommPushConfig,
  testCommPush,
  testTelegramBot,
  clearPushChannel,
  retryCommPushNow,
  quickUssd,
  sendUssdCode,
  cancelUssdSession,
  loadCallStatus,
  dialVoiceCall,
  sendCallDtmf,
  hangupVoiceCall,
  loadAtHistory,
  appendAtLog,
  execAtCmd,
  submitAtCmd,
  clearAtTerminal
});
