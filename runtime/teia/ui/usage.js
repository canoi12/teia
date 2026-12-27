// Usage & Quota Tracker side panel: live provider/agent quotas and local teia usage stats.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { api } from "./api.js";
import { costText, effortText, formatTokens, shortModel } from "./canvas.js";

const WINDOWS = [
  { id: "5h", label: "5h" },
  { id: "24h", label: "24h" },
  { id: "7d", label: "7d" },
  { id: "all", label: "All" },
];

const POLL_LOADING_MS = 300;
const AUTO_REFRESH_MS = 180000;

const NONE = "no data";
const fmtTokens = n => n === undefined ? NONE : formatTokens(n);

// Told by the agents and estimated by teia are never added up.
const costSum = r => [r.cost_usd !== undefined && costText({ cost_usd: r.cost_usd }),
  r.cost_estimated !== undefined && costText({ cost_estimated: r.cost_estimated })].filter(Boolean).join(" + ") || NONE;

// One agent with one model and effort, by what one of its workers takes on average.
function Compared({ g }) {
  const partial = n => n > 0 && n < g.succeeded && html`<small>${n} of ${g.succeeded}</small>`;
  return html`<tr>
    <td title=${`${g.agent}, ${g.model || "default model"}, ${effortText(g)}`}>${g.model ? shortModel(g.model) : "default model"}
      <small>${effortText(g)}</small><small>${g.agent}</small></td>
    <td>${g.succeeded}<small>${g.ended > g.succeeded ? "of " + g.ended : ""}</small></td>
    <td>${g.duration_ms === undefined ? NONE : (g.duration_ms / 1000).toFixed(1) + " s"}
      <small>${g.requests === undefined ? "calls: ?" : `${+g.requests.toFixed(1)} call${g.requests === 1 ? "" : "s"}`}</small></td>
    <td>${g.tokens_in === undefined ? NONE : html`${fmtTokens(g.tokens_in)} in
      ${g.tokens_cached !== undefined && html`<small>${fmtTokens(g.tokens_cached)} cached</small>`}<small>${g.tokens_out === undefined ? "out not told" : fmtTokens(g.tokens_out) + " out"}</small>`}</td>
    <td>${g.cost_usd === undefined && g.cost_estimated === undefined && NONE}
      ${g.cost_usd !== undefined && html`<div>${costText({ cost_usd: g.cost_usd })}${partial(g.cost_told)}</div>`}
      ${g.cost_estimated !== undefined && html`<div>${costText({ cost_estimated: g.cost_estimated })}${partial(g.cost_guessed)}</div>`}</td>
  </tr>`;
}

function fmtUpdated(ms) {
  if (!ms) return "";
  const s = Math.max(0, Math.floor((Date.now() - ms) / 1000));
  if (s < 10) return "updated just now";
  if (s < 60) return `updated ${s}s ago`;
  const m = Math.floor(s / 60);
  if (m < 60) return `updated ${m}m ago`;
  return `updated ${Math.floor(m / 60)}h ago`;
}

function fmtReset(resetsAt) {
  if (resetsAt == null || resetsAt === "") return "";
  const ms = typeof resetsAt === "number" ? resetsAt : Date.parse(resetsAt);
  if (!Number.isFinite(ms)) return String(resetsAt);
  const diffS = Math.floor((ms - Date.now()) / 1000);
  if (diffS <= 60) return "resets soon";
  const d = Math.floor(diffS / 86400);
  const h = Math.floor((diffS % 86400) / 3600);
  const m = Math.floor((diffS % 3600) / 60);
  if (d > 0) return `resets in ${d}d ${h}h`;
  if (h > 0) return `resets in ${h}h ${m}m`;
  return `resets in ${m}m`;
}

function meterClass(pct) {
  if (pct >= 85) return "meter-fill meter-high";
  if (pct >= 60) return "meter-fill meter-warn";
  return "meter-fill";
}

function QuotaCard({ item }) {
  return html`<div class="quota-card">
    <div class="quota-head">
      <strong>${item.label || item.name}</strong>
      ${item.plan && html`<span class="plan-tag">${item.plan}</span>`}
      <small>${item.kind}</small>
    </div>
    ${item.error && html`<p class="quota-err">${item.error}</p>`}
    ${(item.windows || []).map((w, i) => {
      const pct = Math.max(0, Math.min(100, Math.round(Number(w.used_pct) || 0)));
      const resetText = fmtReset(w.resets_at);
      return html`<div key=${i} class="quota-win">
        <div class="quota-win-head">
          <span>${w.label}</span>
          <span>${pct}%${resetText ? " · " + resetText : ""}</span>
        </div>
        <div class="meter"><div class=${meterClass(pct)} style=${{ width: pct + "%" }}></div></div>
      </div>`;
    })}
    ${(item.metrics || []).length > 0 && html`<div class="quota-metrics">
      ${item.metrics.map((m, i) => html`<div key=${i} class="quota-metric">
        <span>${m.label}</span><b>${m.value}</b>
      </div>`)}
    </div>`}
    ${item.note && html`<p class="quota-note">${item.note}</p>`}
  </div>`;
}

export function UsagePanel({ onClose }) {
  const [win, setWin] = useState("24h");
  const [data, setData] = useState(null);
  const [err, setErr] = useState("");
  const [, setTick] = useState(0);
  const timer = useRef();

  const load = async (windowId, refresh, isStale) => {
    clearTimeout(timer.current);
    try {
      const qs = `window=${encodeURIComponent(windowId)}${refresh ? "&refresh=1" : ""}`;
      const r = await api(`/api/usage?${qs}`);
      if (isStale()) return;
      setData(r);
      setErr("");
      const nextMs = r.quotas && r.quotas.loading ? POLL_LOADING_MS : AUTO_REFRESH_MS;
      timer.current = setTimeout(() => load(windowId, false, isStale), nextMs);
    } catch (e) {
      if (isStale()) return;
      setErr(e.message);
      timer.current = setTimeout(() => load(windowId, false, isStale), 5000);
    }
  };

  useEffect(() => {
    let stale = false;
    load(win, false, () => stale);
    const tickId = setInterval(() => setTick(t => t + 1), 30000);
    return () => {
      stale = true;
      clearTimeout(timer.current);
      clearInterval(tickId);
    };
  }, [win]);

  const refreshNow = () => {
    let stale = false;
    load(win, true, () => stale);
  };

  const quotas = (data && data.quotas) || { items: [], loading: false };
  const tracked = (data && data.tracked) || { agents: [], chats: [], totals: {} };
  const totals = tracked.totals || {}, groups = tracked.groups || [];

  return html`<aside class="usage-panel">
    <h2>Usage<button class="icon" aria-label="Close" onClick=${onClose}>×</button></h2>
    <div class="usage-head-meta">
      <small>${quotas.loading ? "Refreshing quotas..." : fmtUpdated(quotas.updated_at)}</small>
      <button type="button" disabled=${quotas.loading} onClick=${refreshNow}>↻ Refresh</button>
    </div>
    ${err && html`<p class="problem">${err}</p>`}

    <h3>Quotas & Limits</h3>
    ${quotas.loading && !quotas.items.length && html`<p class="hint">Checking quotas...</p>`}
    ${!quotas.loading && !quotas.items.length && html`<p class="hint">No quota probes available.</p>`}
    <div class="quota-list">
      ${quotas.items.map(item => html`<${QuotaCard} key=${item.id} item=${item} />`)}
    </div>

    <h3>Tracked by teia</h3>
    <div class="chips usage-windows">
      ${WINDOWS.map(w => html`<button key=${w.id} type="button"
        class=${win === w.id ? "chip active" : "chip"}
        onClick=${() => setWin(w.id)}>${w.label}</button>`)}
    </div>
    <p class="usage-totals">
      ${totals.tasks || 0} tasks · ${fmtTokens(totals.tokens_in)} in · ${fmtTokens(totals.tokens_out)} out · ${costSum(totals)}
    </p>
    ${tracked.agents.length > 0 && html`<table class="usage-table">
      <thead><tr><th>Agent</th><th>Tasks</th><th>Tokens</th><th>Cost</th></tr></thead>
      <tbody>
        ${tracked.agents.map(a => html`<tr key=${a.agent}>
          <td>${a.agent}</td>
          <td>${a.tasks}${a.failed > 0 ? ` (${a.failed} err)` : ""}</td>
          <td>${fmtTokens(a.tokens_in)} / ${fmtTokens(a.tokens_out)}</td>
          <td title=${a.cost_untold > 0 ? `${a.cost_untold} of ${a.tasks} without a known cost` : ""}>${costSum(a)}</td>
        </tr>`)}
      </tbody>
    </table>`}
    ${groups.length > 0 && html`<h3>Compare workers</h3>
    <p class="hint">What one worker takes on average, among those that ended well.</p>
    <table class="usage-table usage-compare">
      <thead><tr><th>Model</th><th>Ok</th><th>Time</th><th>Tokens</th><th>Cost</th></tr></thead>
      <tbody>${groups.map(g => html`<${Compared} key=${JSON.stringify([g.agent, g.model, g.effort])} g=${g} />`)}</tbody>
    </table>`}
    ${tracked.agents.length > 0 && html`<p class="hint">A cost with ~ is estimated by teia from published API prices, because the agent does not tell it.
      The others are told by the agent. A subscription may charge neither.</p>`}
    ${tracked.chats.length > 0 && html`<h3>Chat models</h3>
    <table class="usage-table">
      <thead><tr><th>Model</th><th>Chats</th><th>In</th><th>Cached</th></tr></thead>
      <tbody>
        ${tracked.chats.map(c => html`<tr key=${c.model}>
          <td title=${c.model}>${c.model}</td>
          <td>${c.chats}</td>
          <td>${fmtTokens(c.tokens_in)}</td>
          <td>${fmtTokens(c.tokens_cached)}</td>
        </tr>`)}
      </tbody>
    </table>`}
    ${!tracked.agents.length && !tracked.chats.length && html`<p class="hint">No activity tracked in this window.</p>`}
  </aside>`;
}
