"use strict";

const $ = (s) => document.querySelector(s);
let state = { providers: [], accounts: [], settings: {}, status: null };

async function api(method, path, body) {
  const raw = await window.SignHubApi.request(method, path, body ? JSON.stringify(body) : "");
  return typeof raw === "string" ? JSON.parse(raw) : raw;
}

function toast(msg) {
  const t = $("#toast");
  t.textContent = msg;
  t.classList.add("show");
  setTimeout(() => t.classList.remove("show"), 2600);
}

function esc(s) {
  return String(s == null ? "" : s).replace(/[&<>"']/g, (c) =>
    ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
}

async function load() {
  const cfg = await api("GET", "/api/config");
  state.providers = cfg.providers || [];
  state.accounts = cfg.accounts || [];
  state.settings = cfg.settings || {};
  state.status = await api("GET", "/api/status");
  renderHome();
  renderConfig();
}
window.__signhubReload = load;

function todayResult(providerId) {
  const rows = (state.status && state.status.today) || [];
  return rows.filter((r) => r.provider === providerId);
}

function renderHome() {
  const today = (state.status && state.status.today) || [];
  const done = today.filter((r) => r.status === "success" || r.status === "already").length;
  $("#summary").textContent = `今日已完成 ${done} 条 · 连签 ${state.status ? state.status.streak : 0} 天`;
  $("#cards").innerHTML = state.providers.map((p) => {
    const accts = state.accounts.filter((a) => a.provider === p.id);
    const results = todayResult(p.id);
    const worst = results.find((r) => r.status === "failed") || results[0];
    const badge = worst
      ? `<span class="badge ${esc(worst.status)}">${esc(statusText(worst.status))}</span>`
      : `<span class="badge">${accts.length ? "今日未签" : "未配置"}</span>`;
    const meta = worst
      ? esc(worst.message || "") + (worst.balance ? ` · 余额 ${esc(worst.balance)}` : "")
      : (p.note || "");
    return `<div class="card">
      <div class="row"><span class="name">${esc(p.name)}</span>${badge}</div>
      <div class="meta">${accts.length} 个账号${meta ? " · " + meta : ""}</div>
      <div class="actions">
        <button class="primary" onclick="checkin('${p.id}')">签到</button>
        <button onclick="testProvider('${p.id}')">测试</button>
        ${p.login_url ? `<button onclick="window.SignHubApi.openLogin('${p.id}')">网页登录</button>` : ""}
      </div>
    </div>`;
  }).join("");
}

function statusText(s) {
  return { success: "已签到", already: "今日已签", failed: "失败", skipped: "已跳过" }[s] || s;
}

async function checkin(id) {
  toast("签到中…");
  const r = await api("POST", "/api/checkin/" + id);
  toast((r.results || []).map((x) => x.message).join("；") || r.message || "完成");
  await load();
}

async function testProvider(id) {
  toast("测试中…");
  const r = await api("POST", "/api/test/" + id);
  toast((r.results || []).map((x) => x.message).join("；") || r.message || "完成");
}

$("#btn-all").addEventListener("click", async (e) => {
  e.target.disabled = true;
  toast("全部签到中…");
  try {
    const r = await api("POST", "/api/checkin/all");
    toast(r.summary || "完成");
    await load();
  } finally { e.target.disabled = false; }
});

async function renderLogs() {
  const r = await api("GET", "/api/logs?limit=200");
  $("#logs").innerHTML = (r.logs || []).map((l) => `
    <div class="log">
      <div>${esc(providerName(l.provider))} · ${esc(statusText(l.status))}${l.points ? " · +" + esc(l.points) : ""}</div>
      <div class="meta">${esc(l.date || "")} ${esc(l.label || "")} ${esc(l.message || "")}</div>
    </div>`).join("") || "<p class='hint'>暂无记录</p>";
}

function providerName(id) {
  const p = state.providers.find((x) => x.id === id);
  return p ? p.name : id;
}

async function renderStats() {
  const s = await api("GET", "/api/stats");
  $("#stats").innerHTML = `<div class="stat-grid">
    <div class="stat"><b>${s.streak || 0}</b><span>连续签到天数</span></div>
    <div class="stat"><b>${s.total_success || 0}</b><span>累计成功</span></div>
    <div class="stat"><b>${s.total_points || 0}</b><span>累计积分</span></div>
    <div class="stat"><b>${s.month_done_days || 0}</b><span>本月签到天数</span></div>
  </div>`;
  const heat = await api("GET", "/api/heat");
  $("#heat").innerHTML = (heat.cells || []).map((c) =>
    `<i class="${c.done ? "on" : ""}" title="${esc(c.date)}"></i>`).join("");
}

function renderConfig() {
  $("#set-reminder").checked = !!state.settings.reminder_enabled;
  $("#set-reminder-time").value = state.settings.reminder_time || "09:00";
  $("#set-auto").checked = !!state.settings.auto_enabled;

  $("#config-list").innerHTML = state.providers.map((p) => {
    const accts = state.accounts.filter((a) => a.provider === p.id);
    const blocks = accts.map((a) => accountBlock(p, a)).join("");
    return `<div class="panel">
      <div class="row" style="display:flex;justify-content:space-between;align-items:center">
        <b>${esc(p.name)}</b>
        <span>
          ${p.login_url ? `<button onclick="window.SignHubApi.openLogin('${p.id}')">网页登录</button>` : ""}
          <button onclick="addAccount('${p.id}')">+ 账号</button>
        </span>
      </div>
      ${p.note ? `<p class="hint">${esc(p.note)}</p>` : ""}
      ${blocks || "<p class='hint'>暂无账号</p>"}
    </div>`;
  }).join("");
}

function accountBlock(p, a) {
  const fields = p.fields.map((f) => `
    <div class="field"><span>${esc(f.label)}${f.hint ? "（" + esc(f.hint) + "）" : ""}</span>
      ${f.secret && (a.fields[f.key] || "").length > 80
        ? `<textarea data-acct="${a.id}" data-field="${f.key}">${esc(a.fields[f.key] || "")}</textarea>`
        : `<input type="${f.secret ? "password" : "text"}" data-acct="${a.id}" data-field="${f.key}" value="${esc(a.fields[f.key] || "")}">`}
    </div>`).join("");
  return `<div class="card">
    <label>备注名 <input type="text" data-acct="${a.id}" data-field="__label" value="${esc(a.label || "")}" style="width:55%"></label>
    <label>启用 <input type="checkbox" data-acct="${a.id}" data-field="__enabled" ${a.enabled ? "checked" : ""}></label>
    ${fields}
    <div class="actions">
      <button class="primary" onclick="saveAccount('${a.id}')">保存</button>
      <button onclick="deleteAccount('${a.id}')">删除账号</button>
    </div>
  </div>`;
}

async function addAccount(providerId) {
  await api("POST", "/api/accounts", { provider: providerId, label: "账号", enabled: true, fields: {} });
  await load();
}

async function saveAccount(id) {
  const fields = {};
  let label = "", enabled = true;
  document.querySelectorAll(`[data-acct="${id}"]`).forEach((el) => {
    const k = el.dataset.field;
    if (k === "__label") label = el.value;
    else if (k === "__enabled") enabled = el.checked;
    else fields[k] = el.value.trim();
  });
  await api("POST", "/api/accounts", { id, label, enabled, fields });
  toast("已保存");
  await load();
}

async function deleteAccount(id) {
  if (!confirm("删除这个账号及其凭据？")) return;
  await api("POST", "/api/accounts/delete", { id });
  await load();
}

$("#btn-save-settings").addEventListener("click", async () => {
  await api("POST", "/api/config", {
    settings: {
      reminder_enabled: $("#set-reminder").checked,
      reminder_time: $("#set-reminder-time").value || "09:00",
      auto_enabled: $("#set-auto").checked,
    },
  });
  toast("设置已保存");
});

$("#btn-test-notify").addEventListener("click", async () => {
  const r = await api("POST", "/api/test_notify");
  toast(r.message || "已发送");
});

$("#btn-reset").addEventListener("click", async () => {
  if (!confirm("清空全部凭据与记录？此操作不可恢复。")) return;
  await api("POST", "/api/reset_creds", { all: true });
  toast("已清空");
  await load();
});

document.querySelectorAll("nav button").forEach((b) => {
  b.addEventListener("click", () => {
    document.querySelectorAll("nav button").forEach((x) => x.classList.remove("active"));
    b.classList.add("active");
    document.querySelectorAll(".tab").forEach((t) => t.classList.remove("active"));
    $("#tab-" + b.dataset.tab).classList.add("active");
    if (b.dataset.tab === "logs") renderLogs();
    if (b.dataset.tab === "stats") renderStats();
    if (b.dataset.tab === "home") load();
  });
});

load().then(async () => {
  // Opening the app (e.g. via Shortcuts automation) auto-checks-in
  // anything not yet done today.
  const r = await api("POST", "/api/auto_run");
  if (r && r.ran) { toast(r.summary || "自动补签完成"); await load(); }
}).catch((e) => toast("加载失败：" + e));
