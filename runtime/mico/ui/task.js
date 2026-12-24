// The panel of a task: what it did, and starting it again or going on from it.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { api } from "./api.js";
import { seconds, silent } from "./canvas.js";

const money = v => "$" + v.toFixed(4);
export const active = t => t.status === "running" || t.status === "queued";

// Details of the selected task; refreshed while it runs and when it changes state.
function useDetail(task, now) {
  const [detail, setDetail] = useState(null);
  const version = `${task.id} ${task.status} ${task.changes || ""} ${task.status === "running" ? now : ""}`;
  useEffect(() => {
    let stale = false;
    api("/api/tasks/" + task.id).then(d => { if (!stale) setDetail(d); }, () => {});
    return () => { stale = true; };
  }, [version]);
  return detail && detail.id === task.id ? detail : null;
}

const Section = ({ title, text }) => text ? html`<h3>${title}</h3><pre>${text}</pre>` : null;

const kind = l => /^(diff |index |--- |\+\+\+ |new file|deleted file|old mode|new mode|similarity|rename )/.test(l) ? "file"
  : l[0] === "+" ? "add" : l[0] === "-" ? "del" : l[0] === "@" ? "at" : "";
// Neighbour lines of the same kind share an element: a long diff would be thousands.
function Diff({ text }) {
  const parts = [];
  for (const l of text.split("\n")) {
    const k = kind(l), last = parts[parts.length - 1];
    if (last && last.k === k) last.lines.push(l); else parts.push({ k, lines: [l] });
  }
  return html`<pre class="diff">${parts.map((p, i) => html`<span key=${i} class=${p.k}>${p.lines.join("\n") + "\n"}</span>`)}</pre>`;
}

// what: "repeat" or "continue"
function Again({ task, what, onStart, onCancel }) {
  const [prompt, setPrompt] = useState("");
  const [edit, setEdit] = useState(task.mode === "edit");
  const [note, setNote] = useState("");
  const [busy, setBusy] = useState(false);
  const first = useRef();
  useEffect(() => { first.current.focus(); }, []);
  const start = async e => {
    e.preventDefault();
    setBusy(true);
    try {
      onStart((await api(`/api/tasks/${task.id}/${what}`, what === "repeat" ? {} : { prompt, mode: edit ? "edit" : "read" })).id);
    } catch (err) {
      setNote(err.message);
      setBusy(false);
    }
  };
  return html`<form class="fields again" onSubmit=${start}>
    ${what === "repeat"
      ? html`<p>Start ${task.agent} again with the same prompt${task.mode === "edit" ? ". It may edit files in this directory:" : ", only to read, in:"}</p><pre>${task.cwd}</pre>`
      : html`<label>what to do next, in the same session<textarea ref=${first} rows="4" value=${prompt} onInput=${e => setPrompt(e.currentTarget.value)} /></label>
        <label class="check"><input type="checkbox" checked=${edit} onChange=${e => setEdit(e.currentTarget.checked)} />it may edit files</label>`}
    <div class="row"><button ref=${what === "repeat" ? first : null} disabled=${busy || what === "continue" && !prompt.trim()}>${what === "repeat" ? "Repeat" : "Continue"}</button>
      <button type="button" onClick=${onCancel}>Cancel</button><small class="problem">${note}</small></div>
  </form>`;
}

export function TaskPanel({ task, now, what, act, onChat, onClose }) {
  const detail = useDetail(task, now);
  const t = { ...task, ...detail, prompt: detail ? detail.prompt : task.prompt };
  const status = [t.status, "time: " + seconds(t, now), t.mode && "mode: " + t.mode, t.model && "model: " + t.model,
    t.cost_usd !== undefined && "cost: " + money(t.cost_usd),
    t.tokens_in !== undefined && `tokens: ${t.tokens_in} / ${t.tokens_out}`, t.cwd].filter(Boolean).join("\n");
  return html`<aside class=${t.diff ? "wide" : ""}>
    <h2>#${t.id} ${t.agent}<button class="icon" aria-label="Close the details" onClick=${onClose}>×</button></h2>
    ${task.quiet && html`<p class="quiet">${silent(task)}. It may be stuck, or thinking for long.</p>`}
    <div class="row">
      ${active(task) ? html`<button class="danger" onClick=${() => act.cancelTask(task.id)}>Cancel this task</button>`
        : html`<button onClick=${() => act.again(task.id, "repeat")}>Repeat</button>
          ${task.session_id && html`<button onClick=${() => act.again(task.id, "continue")}>Continue</button>`}`}
      ${task.chat_id && html`<button onClick=${() => onChat(task)}>Go to its conversation</button>`}
    </div>
    ${what && detail && !active(task) && html`<${Again} key=${what} task=${t} what=${what} onStart=${act.started} onCancel=${() => act.again(task.id, null)} />`}
    <${Section} title="status" text=${status} />
    <${Section} title="prompt" text=${t.prompt} />
    <${Section} title="answer" text=${t.text} />
    <${Section} title="error" text=${t.error} />
    ${t.changes && html`<h3>changes</h3><p title="Compares the repository before and after the task, so it includes whatever else changed there meanwhile">${t.changes} in the repository while it ran</p>`}
    ${t.diff && html`<${Diff} text=${t.diff} />`}
    <${Section} title="raw output (tail)" text=${t.events && t.events.map(e => `${e.stream}  ${e.line}`).join("\n")} />
  </aside>`;
}
