// The panel of a task: what it did, and starting it again or going on from it.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { api } from "./api.js";
import { seconds, silent, shortModel } from "./canvas.js";

const money = v => "$" + v.toFixed(4);
export const active = t => t.status === "running" || t.status === "queued";

// Details of the selected task; polls every 900ms while running and refreshes on state changes.
function useDetail(task) {
  const [detail, setDetail] = useState(null);
  const running = task.status === "running";
  const version = `${task.id} ${task.status} ${task.model || ""} ${task.changes || ""}`;
  useEffect(() => {
    let stale = false, timer;
    const load = async () => {
      try {
        const d = await api("/api/tasks/" + task.id);
        if (!stale) setDetail(d);
      } catch {}
      if (!stale && running) timer = setTimeout(load, 900);
    };
    load();
    return () => { stale = true; clearTimeout(timer); };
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

export function parseDiff(text) {
  if (!text) return [];
  const files = [];
  let cur = null, inHunk = false, lines = [];
  const flush = () => {
    if (!cur) return;
    cur.patch = lines.join("\n");
    if (!cur.path) cur.path = cur.headerPath || "unknown";
    delete cur.headerPath;
    files.push(cur);
  };
  for (const line of text.split("\n")) {
    if (line.startsWith("diff --git ")) {
      flush();
      inHunk = false;
      lines = [line];
      const rest = line.slice(11);
      let headerPath = "";
      const half = (rest.length - 3) / 2;
      if (rest.length > 3 && (rest.length - 3) % 2 === 0 && rest.slice(half, half + 3) === " b/" && rest.slice(0, half) === rest.slice(half + 3)) {
        headerPath = rest.slice(0, half);
      } else {
        const idx = rest.lastIndexOf(" b/");
        headerPath = idx >= 0 ? rest.slice(idx + 3) : rest;
      }
      cur = { path: "", headerPath, added: 0, removed: 0, status: "modified", patch: "" };
      continue;
    }
    if (!cur) continue;
    lines.push(line);
    if (line.startsWith("@@ ")) { inHunk = true; continue; }
    if (!inHunk) {
      if (line.startsWith("new file mode ")) cur.status = "new";
      else if (line.startsWith("deleted file mode ")) cur.status = "deleted";
      else if (line.startsWith("rename from ") || line.startsWith("rename to ")) {
        if (cur.status === "modified") cur.status = "renamed";
        if (line.startsWith("rename to ")) cur.path = line.slice(10);
      } else if (line.startsWith("+++ b/")) cur.path = line.slice(6);
      else if (line.startsWith("--- a/") && !cur.path) cur.path = line.slice(6);
    } else {
      if (line[0] === "+") cur.added++;
      else if (line[0] === "-") cur.removed++;
    }
  }
  flush();
  return files;
}

const splitPath = p => {
  const i = p.lastIndexOf("/");
  return i >= 0 ? { name: p.slice(i + 1), dir: p.slice(0, i + 1) } : { name: p, dir: "" };
};

const ACTIVITY_KINDS = new Set(["edit", "cmd", "read", "text", "error"]);
const kindClass = k => ACTIVITY_KINDS.has(k) ? k : "read";

const formatBody = s => {
  if (typeof s !== "string") return s == null ? "" : String(s);
  const t = s.trimStart();
  if (t.startsWith("{") || t.startsWith("[")) {
    try { return JSON.stringify(JSON.parse(t), null, 2); } catch {}
  }
  return s;
};

const formatDuration = ev => {
  if (!ev.started_at || !ev.at || ev.at <= ev.started_at) return null;
  const ms = ev.at - ev.started_at;
  return ms < 1000 ? `${ms}ms` : `${(ms / 1000).toFixed(1)}s`;
};

const ActivitySection = ({ label, text }) => html`<div class="activity-section">
  <div class="activity-label">${label}</div>
  <pre class="activity-pre">${text}</pre>
</div>`;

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
  const activity = t.activity || [];
  const files = parseDiff(t.diff);
  const startedActive = useRef(active(task));
  const [picked, setPicked] = useState(null);
  const [selectedFile, setSelectedFile] = useState(null);
  const [removing, setRemoving] = useState(false);
  const [expanded, setExpanded] = useState({});
  const listRef = useRef();
  const pinnedRef = useRef(true);

  useEffect(() => { setRemoving(false); setExpanded({}); }, [task.id]);

  const hasDiff = files.length > 0 || (t.changes && t.changes !== "no files changed");
  const tab = picked || (startedActive.current ? "activity" : hasDiff ? "files" : "details");
  const activeFile = selectedFile && files.find(f => f.path === selectedFile);
  const lastEv = activity[activity.length - 1];

  useEffect(() => {
    const el = listRef.current;
    if (el && pinnedRef.current && tab === "activity") {
      el.scrollTop = el.scrollHeight;
    }
  }, [activity.length, tab, lastEv && lastEv.status, lastEv && lastEv.detail]);

  const onScroll = () => {
    const el = listRef.current;
    if (!el) return;
    pinnedRef.current = el.scrollHeight - el.scrollTop - el.clientHeight < 40;
  };

  const status = [t.status, "time: " + seconds(t, now), t.mode && "mode: " + t.mode, t.model && "model: " + t.model,
    t.cost_usd !== undefined && "cost: " + money(t.cost_usd),
    t.tokens_in !== undefined && `tokens: ${t.tokens_in} / ${t.tokens_out}`, t.cwd].filter(Boolean).join("\n");

  return html`<aside class="wide task-panel">
    <h2>
      <span class="task-panel-title">
        <span class="task-panel-id">#${t.id} ${t.agent}</span>
        <span class=${"task-panel-model" + (t.model ? "" : " muted")} title=${t.model || "Agent default model"}>
          ${t.model ? shortModel(t.model) : "default"}
        </span>
      </span>
      <button class="icon" aria-label="Close the details" onClick=${onClose}>×</button>
    </h2>
    ${task.quiet && html`<p class="quiet">${silent(task)}. It may be stuck, or thinking for long.</p>`}
    <div class="row">
      ${active(task) ? html`<button class="danger" onClick=${() => act.cancelTask(task.id)}>Cancel this task</button>`
        : html`<button onClick=${() => act.again(task.id, "repeat")}>Repeat</button>
          ${task.session_id && html`<button onClick=${() => act.again(task.id, "continue")}>Continue</button>`}
          ${removing
            ? html`<button class="danger" onClick=${async () => { if (await act.removeTask(task.id)) onClose(); else setRemoving(false); }}>Delete #${task.id}</button>
              <button onClick=${() => setRemoving(false)}>Cancel</button>`
            : html`<button class="danger" onClick=${() => setRemoving(true)}>Remove</button>`}`}
      ${task.chat_id && html`<button onClick=${() => onChat(task)}>Go to its conversation</button>`}
    </div>
    ${what && detail && !active(task) && html`<${Again} key=${what} task=${t} what=${what} onStart=${act.started} onCancel=${() => act.again(task.id, null)} />`}
    <div class="task-tabs" role="tablist">
      <button role="tab" aria-selected=${tab === "activity"} class=${"task-tab" + (tab === "activity" ? " active" : "")}
        onClick=${() => setPicked("activity")}>
        ${active(task) && html`<i class="dot"></i>`}Activity${activity.length > 0 ? ` (${activity.length})` : ""}
      </button>
      <button role="tab" aria-selected=${tab === "files"} class=${"task-tab" + (tab === "files" ? " active" : "")}
        onClick=${() => setPicked("files")}>
        Files${files.length > 0 ? ` (${files.length})` : ""}${t.live_diff && html`<span class="live-tag">live</span>`}
      </button>
      <button role="tab" aria-selected=${tab === "details"} class=${"task-tab" + (tab === "details" ? " active" : "")}
        onClick=${() => setPicked("details")}>Details</button>
    </div>
    ${tab === "activity" && html`<div class="activity-list" ref=${listRef} onScroll=${onScroll}>
      ${activity.length === 0
        ? html`<p class="hint">${active(task) ? "Waiting for agent activity..." : "No structured activity recorded."}${t.events && t.events.length ? " Inspect Details → raw output (tail) for logs." : ""}</p>`
        : activity.map((ev, i) => {
          const key = ev.id || i;
          const isOpen = !!expanded[key];
          const dur = formatDuration(ev);
          const textBody = ev.input || ev.detail;
          return html`<div key=${key} class=${"activity-item" + (isOpen ? " open" : "")}>
            <button type="button" class="activity-head" aria-expanded=${isOpen}
              onClick=${() => setExpanded(prev => ({ ...prev, [key]: !prev[key] }))}>
              <span class="activity-caret" aria-hidden="true">${isOpen ? "▾" : "▸"}</span>
              <span class=${"kind-badge kind-" + kindClass(ev.kind)}>${ev.kind || "tool"}</span>
              <b class="activity-title">${ev.title || ""}</b>
              ${ev.detail && html`<code class="activity-detail" title=${ev.detail}>${ev.detail}</code>`}
              ${dur && html`<span class="activity-dur">${dur}</span>`}
              <span class="activity-state">
                ${ev.status === "running" ? html`<i class="dot" title="running"></i>`
                  : ev.status === "error" ? html`<span class="activity-status error" title="error">!</span>`
                  : html`<span class="activity-status done" title="done">✓</span>`}
              </span>
            </button>
            ${isOpen && html`<div class="activity-body">
              ${ev.kind === "text"
                ? (textBody ? html`<${ActivitySection} label="Response" text=${textBody} />`
                  : html`<p class="hint">No additional details recorded.</p>`)
                : (ev.detail || ev.input || ev.output) ? html`
                  ${ev.detail && (!ev.input || !String(ev.input).includes(ev.detail)) && html`<${ActivitySection} label="Detail" text=${ev.detail} />`}
                  ${ev.input && html`<${ActivitySection} label="Input" text=${formatBody(ev.input)} />`}
                  ${ev.output && html`<${ActivitySection} label=${ev.status === "error" ? "Error" : "Output"} text=${formatBody(ev.output)} />`}
                ` : html`<p class="hint">No additional details recorded.</p>`}
            </div>`}
          </div>`;
        })}
    </div>`}
    ${tab === "files" && html`<div class="files-tab">
      ${t.changes && html`<p class="changes-summary" title="Compares the repository before and after the task, so it includes whatever else changed there meanwhile">${t.changes}${t.live_diff ? " (live)" : " in the repository while it ran"}</p>`}
      ${files.length > 0 ? html`
        <div class="diff-menu">
          <button class=${"diff-file-btn" + (!activeFile ? " active" : "")} onClick=${() => setSelectedFile(null)}>
            <span class="diff-file-main"><span class="diff-file-name">All files</span></span>
            <span class="diff-stats">${files.length}</span>
          </button>
          ${files.map(f => {
            const { name, dir } = splitPath(f.path);
            const isSel = activeFile && activeFile.path === f.path;
            return html`<button key=${f.path} class=${"diff-file-btn" + (isSel ? " active" : "")} title=${f.path} onClick=${() => setSelectedFile(f.path)}>
              <span class="diff-file-main">
                <span class="diff-file-name">${name}</span>
                ${dir && html`<span class="diff-file-dir">${dir}</span>`}
              </span>
              ${f.status !== "modified" && html`<span class=${"diff-status diff-status-" + f.status}>${f.status === "deleted" ? "del" : f.status === "renamed" ? "ren" : "new"}</span>`}
              <span class="diff-stats"><span class="stat-add">+${f.added}</span> <span class="stat-del">-${f.removed}</span></span>
            </button>`;
          })}
        </div>
        <${Diff} text=${activeFile ? activeFile.patch : t.diff} />
      ` : t.diff ? html`<${Diff} text=${t.diff} />`
        : html`<p class="hint">${t.mode === "read" ? "Read-only task" : active(task) ? "Waiting for file changes..." : "No files changed."}</p>`}
    </div>`}
    ${tab === "details" && html`<div class="details-tab">
      <${Section} title="status" text=${status} />
      <${Section} title="prompt" text=${t.prompt} />
      <${Section} title="answer" text=${t.text} />
      <${Section} title="error" text=${t.error} />
      ${t.events && t.events.length > 0 && html`<details class="raw-events">
        <summary>raw output (tail)</summary>
        <pre>${t.events.map(e => `${e.stream}  ${e.line}`).join("\n")}</pre>
      </details>`}
    </div>`}
  </aside>`;
}
