// Workers that left the canvas: the button that counts them, the panel that lists them, and the question
// of what to do with the workers of a conversation.
import { html, useEffect, useRef, useState } from "./vendor/preact.js";
import { api } from "./api.js";
import { openContextMenu, taskMenuItems } from "./contextmenu.js";
import { Svg } from "./theme.js";
import { CloseIcon, ConfirmDelete, agentClass, color, measures, shortModel } from "./canvas.js";
import { useBack } from "./back.js";

const FADE = 15; // the last seconds, when the card fades

const left = at => Math.max(0, Math.ceil((at - Date.now()) / 1000)); // the page and teia share the clock of the machine
export const isLeaving = t => !!t.closes_at && left(t.closes_at) <= FADE;

// The time until a finished worker leaves the canvas.
export function Countdown({ at }) {
  const [, tick] = useState(0);
  useEffect(() => {
    const timer = setInterval(() => tick(n => n + 1), 1000);
    return () => clearInterval(timer);
  }, []);
  const s = left(at), pad = n => String(n).padStart(2, "0");
  const text = s >= 3600 ? `${Math.floor(s / 3600)}h ${pad(Math.floor(s / 60) % 60)}m` : `${Math.floor(s / 60)}:${pad(s % 60)}`;
  return html`<span class="countdown" role="timer" aria-label=${"Closes in " + text}><${Svg} name="clock" size=${12} />${text}</span>`;
}

export const working = t => t.status === "running" || t.status === "queued";
const many = (n, what) => `${n} ${what}${n === 1 ? "" : "s"}`;

// groups: rows of /api/state already placed in the workspace -> Map of "chat:<id>" or "project:<id>" to { n, chat, dirs }.
export function closedByOwner(groups) {
  const out = new Map();
  for (const g of groups) {
    const key = g.chat_id ? "chat:" + g.chat_id : "project:" + (g.project || 0);
    const cur = out.get(key) || { n: 0, chat: g.chat_id || null, dirs: [] };
    cur.n += g.n;
    if (!g.chat_id) cur.dirs.push(g.cwd || "");
    out.set(key, cur);
  }
  return out;
}

export const ClosedButton = ({ n, cls = "", onClick }) => n > 0 && html`<button type="button" class=${"closed-btn" + (cls ? " " + cls : "")}
  title=${`${many(n, "closed worker")}: see or bring back`}
  onClick=${e => { e.stopPropagation(); onClick(); }}>${n} closed</button>`;

export function ClosedPanel({ group, now, onOpen, onReopen, onDelete, onDeleteAll, onClose }) {
  const [list, setList] = useState(null), [problem, setProblem] = useState("");
  const { n, chat, dirs } = group || { n: 0, chat: null, dirs: [] };
  useEffect(() => {
    let gone = false;
    const from = chat ? ["chat=" + chat] : dirs.map(d => "cwd=" + encodeURIComponent(d));
    Promise.all(from.map(q => api("/api/closed-tasks?" + q))).then(all => {
      if (gone) return;
      setList(all.flatMap(r => r.tasks).sort((a, b) => b.id - a.id));
      setProblem("");
    }, e => { if (!gone) setProblem(e.message); });
    return () => { gone = true; };
  }, [n, chat, dirs.join("\n")]);
  return html`<aside class="closed-panel">
    <h2>Closed workers<span class="focus-actions">
      ${n > 0 && onDeleteAll && html`<${ConfirmDelete} cls="head-btn" label=${`Delete all ${n} closed workers`}
        resetKey=${(chat || dirs.join("\n")) + ":" + n} onConfirm=${() => onDeleteAll(group)} />`}
      <button class="icon head-btn" aria-label="Close the list" onClick=${onClose}><${CloseIcon} /></button>
    </span></h2>
    <p class="hint">Their answers and changes are kept. One that you bring back stays until you close it.</p>
    ${problem && html`<p class="problem">${problem}</p>`}
    ${list && !list.length && html`<p class="hint">No closed workers here.</p>`}
    ${(list || []).map(t => html`<div key=${t.id} class="closed-row" style=${{ "--state": color(t.status) }}
      onContextMenu=${e => openContextMenu(e, taskMenuItems(t, {
        onOpen: () => onOpen(t.id),
        onReopen: () => onReopen(t.id),
        onDelete: onDelete ? async () => { if (await onDelete(t.id)) setList(prev => prev && prev.filter(x => x.id !== t.id)); } : null,
      }))}>
      <button type="button" class="closed-open" title=${t.prompt} onClick=${() => onOpen(t.id)}>
        <span class="closed-top"><i class="focus-task-dot"></i><span class="focus-task-id">#${t.id}</span>
          <span class=${agentClass(t.agent)}>${t.agent}</span>
          ${t.model && html`<span class="focus-task-model">${shortModel(t.model)}</span>`}
          <small>${t.status} · ${measures(t, now)}</small></span>
        <span class="closed-prompt">${t.prompt}</span>
      </button>
      <button type="button" class="explorer-btn" onClick=${() => onReopen(t.id)}>Bring back</button>
    </div>`)}
    ${list && list.length < n && html`<p class="hint">Showing the latest ${list.length} of ${n}.</p>`}
  </aside>`;
}

// A question with a few answers. ask: { title, text, options: [{ id, label, danger }], done(id or null) }
export function Choice({ ask }) {
  const first = useRef();
  useBack(true, () => ask.done(null));
  useEffect(() => {
    first.current.focus();
    const onKey = e => {
      if (e.key !== "Escape") return;
      e.preventDefault(); // the window under the question stays open
      e.stopImmediatePropagation();
      ask.done(null);
    };
    addEventListener("keydown", onKey, true);
    return () => removeEventListener("keydown", onKey, true);
  }, [ask]);
  return html`<div class="choice-backdrop" onPointerDown=${e => { if (e.target === e.currentTarget) ask.done(null); }}>
    <div class="choice" role="alertdialog" aria-modal="true" aria-label=${ask.title}>
      <h2>${ask.title}</h2>
      <p>${ask.text}</p>
      <div class="choice-row">
        <button ref=${first} type="button" onClick=${() => ask.done(null)}>Cancel</button>
        ${ask.options.map(o => html`<button key=${o.id} type="button" class=${o.danger ? "danger" : ""} onClick=${() => ask.done(o.id)}>${o.label}</button>`)}
      </div>
    </div>
  </div>`;
}

// Before a conversation leaves the canvas: "stop", "leave" (also when none works), or null to give up.
export async function askClosing(choose, tasks) {
  const n = tasks.filter(working).length;
  if (!n) return "leave";
  return choose({
    title: "Close this conversation?",
    text: `${many(n, "worker")} of it ${n === 1 ? "is" : "are"} still working. The conversation and its workers are kept either way.`,
    options: [{ id: "leave", label: n === 1 ? "Let it finish" : "Let them finish" }, { id: "stop", label: n === 1 ? "Stop it" : "Stop them", danger: true }],
  });
}

// Before a conversation is deleted: "delete", "keep" (also when it has no workers), or null to give up.
export async function askDeleting(choose, tasks, closed) {
  const n = tasks.length + closed, busy = tasks.filter(working).length;
  if (!n) return "keep";
  return choose({
    title: "Delete its workers too?",
    text: `This conversation started ${many(n, "worker")}${busy ? `, and ${busy} still ${busy === 1 ? "works" : "work"}` : ""}. `
      + `Deleting the conversation deletes its workers and their logs${busy ? ", and stops the ones still working" : ""}. `
      + `Keeping them leaves their record in the project and its logs in the database. The files they changed stay as they are.`,
    options: [{ id: "delete", label: "Delete everything", danger: true }, { id: "keep", label: "Keep the workers" }],
  });
}
