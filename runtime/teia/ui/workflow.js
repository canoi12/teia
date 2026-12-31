// A workflow on the canvas: its runs, step by step, what it asks, and the form with its code, sites and schedule.
import { html, useEffect, useState } from "./vendor/preact.js";
import { api } from "./api.js";
import { Svg } from "./theme.js";
import { ApprovalButtons } from "./task.js";
import { isPaused } from "./extensions.js";

const STATES = { running: "Running", waiting: "Waiting for you", done: "Done", failed: "Failed", cancelled: "Stopped" };
const COLORS = { running: "var(--accent)", waiting: "var(--other)", done: "var(--ok)", failed: "var(--failed)", cancelled: "var(--muted)" };
export const isLive = run => !!run && (run.status === "running" || run.status === "waiting");
const settingsOf = block => (block.meta && block.meta.settings) || {};
const botOf = block => { const m = /^bot:(\d+)$/.exec(block.parent_key || ""); return m && +m[1]; };
const clock = at => new Date(at).toLocaleString([], { dateStyle: "short", timeStyle: "short" });

const scheduleText = s => s ? `${s.days === "weekdays" ? "Weekdays" : "Every day"} at ${s.at}` : "";

// What the closed block says. flow: its run under way, of /api/home.
export function workflowSummary(block, flow) {
  if (flow && flow.status === "failed") return "The last run failed";
  if (flow) return flow.status === "waiting" || flow.asks.length ? "Needs your answer" : flow.step ? `Running: ${flow.step}` : "Running";
  if (isPaused(block)) return "Off: does not run until you turn it on";
  if (!botOf(block)) return "Off: connect it to a bot";
  if (!(block.body || "").trim()) return "Write its code to turn it on";
  return scheduleText(settingsOf(block).schedule) || "Runs when you ask";
}

// The questions of a run, the same on the block and in the inbox. flow: { id, asks }.
export function WorkflowAsk({ flow, ask, act, catalog, refreshModels }) {
  return html`<div key=${ask.id} class="approval" role="group" aria-label="Question of the workflow">
    <pre tabindex="0">${ask.question}</pre>
    <${ApprovalButtons} options=${ask.options} form=${ask.form} catalog=${catalog} refreshModels=${refreshModels}
      onAnswer=${(allow, option, form) => act.answerFlow(flow.id, { question: ask.id, allow, option, form })} />
  </div>`;
}

function Step({ step, index, onChat }) {
  const live = step.status === "running" || step.status === "waiting";
  return html`<li class="flow-step" style=${{ "--state": COLORS[step.status] }}>
    <div class="flow-step-rail" aria-hidden="true">
      <span class=${"flow-step-node" + (live ? " live" : "")}>${index}</span>
    </div>
    <div class="flow-step-card">
      <details>
        <summary><span class="flow-step-name">${step.name}</span><span class="flow-step-badge">${STATES[step.status] || step.status}</span></summary>
        <div class="flow-step-detail">
          ${step.error && html`<div class="problem">${step.error}</div>`}
          ${step.value && html`<pre tabindex="0">${step.value}</pre>`}
          ${!step.error && !step.value && html`<small class="muted">${step.status === "done" ? "It gave no result." : "No result yet."}</small>`}
          ${step.chat && html`<button type="button" class="link" onClick=${() => onChat(step)}>Open the conversation</button>`}
        </div>
      </details>
    </div>
  </li>`;
}

function Editor({ block, bots, busy, run }) {
  const settings = settingsOf(block), saved = {
    title: block.title, body: block.body || "", sites: (settings.sites || []).join("\n"),
    at: settings.schedule ? settings.schedule.at : "", days: settings.schedule ? settings.schedule.days : "every",
  };
  const [draft, setDraft] = useState(null), [files, setFiles] = useState(null);
  const now = draft || saved, edit = change => setDraft({ ...now, ...change });
  useEffect(() => { api("/api/workflows/files").then(setFiles).catch(() => {}); }, []);
  const save = async e => {
    e.preventDefault();
    const ok = await run(act => act.updateExtension(block.id, { title: now.title, body: now.body, settings: {
      sites: now.sites.split(/[\s,]+/).filter(Boolean), schedule: now.at ? { at: now.at, days: now.days } : null } }));
    if (ok) setDraft(null);
  };
  const bot = botOf(block);
  return html`<form class="ext-form" onSubmit=${save}>
    <label class="ext-field"><span>Works with</span>
      <select value=${bot ? "bot:" + bot : ""} disabled=${busy} onChange=${e => { const parent_key = e.currentTarget.value; run(act => act.updateExtension(block.id, { parent_key })); }}>
        <option value="">Nothing (off)</option>
        ${bots.map(b => html`<option key=${b.id} value=${"bot:" + b.id}>${b.name}</option>`)}
      </select>
    </label>
    <label class="ext-field"><span>Name</span><input type="text" value=${now.title} maxlength="100" required onInput=${e => edit({ title: e.currentTarget.value })} /></label>
    <label class="flow-code"><span>Code (Lua)</span>
      <textarea rows="12" spellcheck="false" value=${now.body} onInput=${e => edit({ body: e.currentTarget.value })}
        placeholder=${'local ok = flow.ask("start", "Shall I begin?")\nreturn ok'}></textarea></label>
    ${files && files.files.length > 0 && html`<label class="ext-field"><span>From a file</span>
      <select value="" onChange=${e => { const f = files.files[+e.currentTarget.value]; e.currentTarget.value = ""; if (f) edit({ body: f.code }); }}>
        <option value="">Choose...</option>
        ${files.files.map((f, i) => html`<option key=${f.name} value=${String(i)}>${f.name}</option>`)}
      </select></label>`}
    ${files && html`<p class="hint">Your own scripts go in ${files.dir}. Choosing one copies it here.</p>`}
    <label class="flow-code"><span>Sites it may read, one per line</span>
      <textarea rows="2" spellcheck="false" value=${now.sites} placeholder="example.com" onInput=${e => edit({ sites: e.currentTarget.value })}></textarea></label>
    <div class="ext-field"><span>Runs by itself at</span>
      <input type="time" value=${now.at} aria-label="Time of the day" onInput=${e => edit({ at: e.currentTarget.value.slice(0, 5) })} />
      <select value=${now.days} disabled=${!now.at} aria-label="Days" onChange=${e => edit({ days: e.currentTarget.value })}>
        <option value="every">Every day</option><option value="weekdays">Weekdays</option>
      </select>
    </div>
    ${now.at && html`<p class="hint">Only while teia is open. The bot works then with the usual permissions; a worker always asks you first.</p>`}
    ${draft && html`<div class="approval-actions">
      <button type="submit" class="allow" disabled=${busy}>${busy ? "Saving..." : "Save"}</button>
      <button type="button" disabled=${busy} onClick=${() => setDraft(null)}>Discard</button>
    </div>`}
  </form>`;
}

// flow: its run under way, of /api/home, which also tells when to read it again.
export function WorkflowPanel({ block, bots, flow, catalog, refreshModels, act }) {
  const [view, setView] = useState(null), [shown, setShown] = useState(null), [busy, setBusy] = useState(false), [problem, setProblem] = useState("");
  const [editing, setEditing] = useState(!(block.body || "").trim());
  const load = () => api(`/api/workflows/${block.id}${shown ? "/runs/" + shown : ""}`).then(setView, e => setProblem(e.message));
  const sign = flow ? JSON.stringify([flow.id, flow.status, flow.step, flow.asks.map(a => a.id)]) : "";
  const last = view && view.run, live = isLive(last);
  useEffect(() => { load(); }, [block.id, shown, sign]);
  useEffect(() => {
    if (!live) return;
    const timer = setInterval(load, 1500);
    return () => clearInterval(timer);
  }, [live, shown, block.id]);
  const run = async fn => {
    setBusy(true); setProblem("");
    try { await fn(act); return true; } catch (e) { setProblem(e.message); return false; } finally { setBusy(false); }
  };
  const post = (path, then) => run(async () => { await api(path, {}); if (then) then(); await load(); });
  const bot = botOf(block), paused = isPaused(block), ready = bot && !paused && (block.body || "").trim();
  const anyLive = isLive(flow) || live, runs = view ? view.runs : [];
  const answering = { ...act, answerFlow: async (...args) => { const ok = await act.answerFlow(...args); await load(); return ok; } };
  return html`<div class="flow">
    <div class="approval-actions">
      ${anyLive ? html`<button type="button" disabled=${busy} onClick=${() => post(`/api/workflows/runs/${isLive(flow) ? flow.id : last.id}/cancel`)}><${Svg} name="stop" size=${12} /> Stop</button>`
        : html`<button type="button" class="allow" disabled=${busy || !ready} title=${ready ? "" : paused ? "Turn it on first" : bot ? "Write its code first" : "Connect it to a bot first"}
            onClick=${() => post(`/api/workflows/${block.id}/run`, () => setShown(null))}><${Svg} name="play" size=${12} /> Run</button>`}
      ${!anyLive && last && (last.status === "failed" || last.status === "cancelled") && html`<button type="button" disabled=${busy || paused}
        title="Goes on from the step that failed, with the code of that run" onClick=${() => post(`/api/workflows/runs/${last.id}/resume`)}>Go on from there</button>`}
      ${runs.length > 1 && html`<select class="flow-runs" aria-label="Run" value=${String(last ? last.id : "")} onChange=${e => { const id = +e.currentTarget.value; setShown(id === runs[0].id ? null : id); }}>
        ${runs.map(r => html`<option key=${r.id} value=${String(r.id)}>${clock(r.started_at)} · ${STATES[r.status]}</option>`)}
      </select>`}
    </div>
    ${problem && html`<div class="problem" role="alert">${problem}</div>`}
    ${last && html`<div class="flow-run">
      <div class="flow-state" role="status" style=${{ "--state": COLORS[last.status] }}><span class="focus-task-dot"></span><b>${STATES[last.status]}</b>
        <small class="muted">${clock(last.started_at)}${last.started_by === "schedule" ? ", by itself" : ""}</small></div>
      ${last.asks.map(a => html`<${WorkflowAsk} key=${a.id} flow=${last} ask=${a} act=${answering} catalog=${catalog} refreshModels=${refreshModels} />`)}
      ${last.steps.length > 0 && html`<ol class="flow-steps">${last.steps.map((s, idx) => html`<${Step} key=${s.id} step=${s} index=${idx + 1}
        onChat=${step => act.openChat("bot:" + bot, step.chat, step.name)} />`)}</ol>`}
      ${last.error && html`<div class="problem">${last.error}</div>`}
      ${last.value && html`<div class="flow-result"><small class="muted">Result</small><pre tabindex="0">${last.value}</pre></div>`}
      ${last.output && html`<details><summary><small class="muted">Printed</small></summary><pre tabindex="0">${last.output}</pre></details>`}
    </div>`}
    <button type="button" class="link" aria-expanded=${editing} onClick=${() => setEditing(e => !e)}>${editing ? "Hide the code and schedule" : "Code and schedule"}</button>
    ${editing && html`<${Editor} block=${block} bots=${bots} busy=${busy} run=${run} />`}
  </div>`;
}
